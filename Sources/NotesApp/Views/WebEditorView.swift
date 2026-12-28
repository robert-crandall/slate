import SwiftUI
import WebKit
import AppKit

/// Serves the bundled TipTap editor files over `notes-editor://app/...`
/// so ES modules and CSS load cleanly without `file://` CORS restrictions.
final class EditorBundleSchemeHandler: NSObject, WKURLSchemeHandler {
    private let bundleDir: URL

    init(bundleDir: URL) {
        self.bundleDir = bundleDir
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        var relPath = url.path
        if relPath.hasPrefix("/") { relPath.removeFirst() }
        if relPath.isEmpty { relPath = "index.html" }

        let fileURL = bundleDir.appendingPathComponent(relPath).standardizedFileURL
        guard fileURL.path.hasPrefix(bundleDir.standardizedFileURL.path),
              let data = try? Data(contentsOf: fileURL) else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }

        let mime = Self.mimeType(for: fileURL.pathExtension)
        let response = URLResponse(
            url: url,
            mimeType: mime,
            expectedContentLength: data.count,
            textEncodingName: mime.hasPrefix("text/") || mime.contains("javascript") ? "utf-8" : nil
        )
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}

    private static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html": return "text/html"
        case "js", "mjs": return "application/javascript"
        case "css": return "text/css"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "woff2": return "font/woff2"
        default: return "application/octet-stream"
        }
    }
}

/// Markdown images use a vault-relative path. Embeds also need the current note's lookup rules.
@MainActor
final class VaultAssetSchemeHandler: NSObject, WKURLSchemeHandler {
    private let store: VaultStore

    init(store: VaultStore) {
        self.store = store
    }

    private func path(for url: URL) -> String? {
        if url.host == "embed" {
            guard let note = store.selectedNoteID,
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  items.first(where: { $0.name == "generation" })?.value == String(store.editorLoadGeneration),
                  items.first(where: { $0.name == "note" })?.value == note,
                  let target = items.first(where: { $0.name == "target" })?.value else { return nil }
            return store.images.resolve(target, from: note)
        }
        guard url.host?.isEmpty != false else { return nil }
        // Markdown destinations can already contain escapes before the editor encodes the URL.
        let path = url.path(percentEncoded: false)
        guard let relative = VaultImageIndex.relativePath(path.removingPercentEncoding ?? path) else { return nil }
        let vault = store.vaultURL.standardizedFileURL.resolvingSymlinksInPath()
        let resolved = vault.appendingPathComponent(relative).resolvingSymlinksInPath().path
        let prefix = vault.path.hasSuffix("/") ? vault.path : vault.path + "/"
        guard resolved.hasPrefix(prefix) else { return nil }
        return String(resolved.dropFirst(prefix.count))
    }

    private func read(_ path: String) throws -> Data {
        let vault = store.vaultURL.standardizedFileURL.resolvingSymlinksInPath()
        let root = open(vault.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(root) }
        // A folder or file can become a symlink after indexing. Check every component at open.
        let fd = openat(root, path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw URLError(.badURL) }
        return try file.readToEnd() ?? Data()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        guard let path = path(for: url), !path.contains("\0"),
              let data = try? read(path) else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }

        let mime = VaultImageIndex.mimeTypes[(path as NSString).pathExtension.lowercased()] ?? "application/octet-stream"

        let response = URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil)
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}
}

struct TableSelection: Equatable {
    let path: String
    let generation: Int
    let id: String
    let includesHeader: Bool
    let rows: Int
    let columns: Int
}

extension VaultStore {
    var activeTable: TableSelection? {
        guard editorSurfaceMode == .wysiwyg, !isSwitchingVault,
              let selection = editorController.tableSelection,
              selection.path == selectedNoteID, selection.generation == editorLoadGeneration,
              editorController.isReady, !editorController.isReadOnly else { return nil }
        return selection
    }
}

@MainActor
@Observable
final class EditorBridgeController {
    weak var sourceView: NSTextView?
    fileprivate(set) var tableSelection: TableSelection?
    fileprivate var propertiesExpanded = false
    weak var webView: WKWebView?
    var isReady = false
    private(set) var isReadOnly = true
    private(set) var finishingEdits = false
    private var pendingLoad: (markdown: String, path: String, readOnly: Bool, generation: Int)?
    private var pendingTheme: (style: String, mode: String)?
    private var pendingZoom: Double?
    private var wikiLinks: WikiLinkIndex?
    private var pendingFlushes: [UUID: @MainActor (Bool) -> Void] = [:]

    func attach(webView: WKWebView) {
        self.webView = webView
        resetBridgeState()
    }

    func detach(webView: WKWebView) {
        guard self.webView === webView else { return }
        self.webView = nil
        resetBridgeState()
    }

    private func resetBridgeState() {
        tableSelection = nil
        isReady = false
        isReadOnly = true
        finishingEdits = false
        pendingLoad = nil
        pendingTheme = nil
        pendingZoom = nil
        wikiLinks = nil
        let callbacks = pendingFlushes.values
        pendingFlushes.removeAll()
        for callback in callbacks { callback(false) }
    }

    func loadDocument(markdown: String, path: String, readOnly: Bool, generation: Int) {
        tableSelection = nil
        isReadOnly = readOnly
        finishingEdits = false
        guard isReady, let webView else {
            pendingLoad = (markdown, path, readOnly, generation)
            return
        }
        pendingLoad = nil
        let payload: [String: Any] = [
            "markdown": markdown,
            "path": path,
            "generation": generation,
            "readOnly": readOnly,
            "propertiesExpanded": propertiesExpanded
        ]
        callJS("window.notesBridge?.loadDocument", jsonObject: payload, in: webView)
    }

    func applyLinkEdits(markdown: String, path: String, generation: Int) {
        if pendingLoad?.generation == generation {
            pendingLoad?.path = path
            pendingLoad?.markdown = markdown
        }
        guard isReady, let webView else { return }
        callJS("window.notesBridge.applyLinkEdits", jsonObject: [
            "markdown": markdown, "path": path, "generation": generation
        ], in: webView)
    }

    func setTheme(style: AppThemeStyle, scheme: ColorScheme) {
        let mode = scheme == .dark ? "dark" : "light"
        guard isReady, let webView else {
            pendingTheme = (style.rawValue, mode)
            return
        }
        pendingTheme = nil
        callJS("window.notesBridge?.setTheme", jsonObject: ["theme": style.rawValue, "mode": mode], in: webView)
    }

    func setZoom(_ zoom: Double) {
        guard isReady, let webView else {
            pendingZoom = zoom
            return
        }
        pendingZoom = nil
        webView.evaluateJavaScript("window.notesBridge?.setZoom(\(zoom))", completionHandler: nil)
    }

    func setReadOnly(_ readOnly: Bool, finishingEdits: Bool = false) {
        if readOnly { tableSelection = nil }
        // A flush locks new input but must let already accepted image saves finish.
        self.finishingEdits = readOnly && finishingEdits && (!isReadOnly || self.finishingEdits)
        isReadOnly = readOnly
        pendingLoad?.readOnly = readOnly
        guard isReady, let webView else { return }
        webView.evaluateJavaScript("window.notesBridge?.setReadOnly(\(readOnly), \(self.finishingEdits))", completionHandler: nil)
    }

    func refreshImageEmbeds() {
        guard isReady, let webView else { return }
        webView.evaluateJavaScript("window.notesBridge?.refreshImageEmbeds()", completionHandler: nil)
    }

    func setWikiLinks(_ index: WikiLinkIndex) {
        guard wikiLinks !== index else { return }
        let changed = wikiLinks?.suggestions != index.suggestions
        wikiLinks = index
        if changed && isReady { sendWikiLinks() }
    }

    private func sendWikiLinks() {
        guard let webView, let wikiLinks else { return }
        let notes = wikiLinks.suggestions.map {
            ["title": $0.title, "path": $0.path, "target": $0.target]
        }
        callJS("window.notesBridge?.setWikiLinks", jsonObject: ["notes": notes], in: webView)
    }

    func scrollToHeading(_ index: Int) {
        guard isReady, let webView else { return }
        webView.evaluateJavaScript("window.notesBridge?.scrollToHeading(\(index))", completionHandler: nil)
    }

    func scrollToHeading(_ heading: String, preferSlug: Bool, path: String, generation: Int) {
        guard isReady, let webView else { return }
        callJS("window.notesBridge?.scrollToHeading", jsonObject: [
            "heading": heading, "preferSlug": preferSlug, "path": path, "generation": generation
        ], in: webView)
    }

    func runTableCommand(_ command: String, selection: TableSelection) {
        guard isReady, !isReadOnly, selection == tableSelection, let webView else { return }
        webView.window?.makeFirstResponder(webView)
        callJS("window.notesBridge?.runTableCommand", jsonObject: [
            "command": command, "id": selection.id, "path": selection.path, "generation": selection.generation
        ], in: webView)
    }

    func runFormatCommand(_ command: String) {
        guard isReady, let webView else { return }
        let escaped = command.replacingOccurrences(of: "'", with: "\\'")
        webView.evaluateJavaScript("window.notesBridge?.runFormatCommand('\(escaped)')", completionHandler: nil)
    }

    func openFind(withReplace: Bool = false) {
        guard isReady, !withReplace || !isReadOnly, let webView else { return }
        webView.window?.makeFirstResponder(webView)
        webView.evaluateJavaScript("window.notesBridge?.openFind(\(withReplace))", completionHandler: nil)
    }

    var canFlush: Bool {
        isReady && webView != nil
    }

    func flushSave(completion: @escaping @MainActor (Bool) -> Void) {
        guard isReady, let webView else {
            completion(true)
            return
        }
        // Acknowledge on the same message channel as contentChanged, after the edit.
        let id = UUID()
        pendingFlushes[id] = completion
        webView.evaluateJavaScript("window.notesBridge.flushSave('\(id.uuidString)')") { [weak self] _, error in
            if error != nil { self?.finishFlush(id, success: false) }
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.finishFlush(id, success: false)
        }
    }

    func finishFlush(_ id: UUID, success: Bool) {
        pendingFlushes.removeValue(forKey: id)?(success)
    }

    func markReady(from sourceWebView: WKWebView? = nil) {
        if let sourceWebView, self.webView !== sourceWebView {
            return
        }
        isReady = true
        sendWikiLinks()
        if let theme = pendingTheme, let webView {
            pendingTheme = nil
            callJS("window.notesBridge?.setTheme", jsonObject: ["theme": theme.style, "mode": theme.mode], in: webView)
        }
        if let zoom = pendingZoom, let webView {
            pendingZoom = nil
            webView.evaluateJavaScript("window.notesBridge?.setZoom(\(zoom))", completionHandler: nil)
        }
        if let load = pendingLoad {
            loadDocument(markdown: load.markdown, path: load.path, readOnly: load.readOnly, generation: load.generation)
        }
    }

    private func callJS(_ fn: String, jsonObject: [String: Any], in webView: WKWebView) {
        guard let data = try? JSONSerialization.data(withJSONObject: jsonObject),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("\(fn)(\(json))", completionHandler: nil)
    }
}

// WebKit's File objects only expose a basename. Only AppKit can identify a Finder
// drop as an existing vault file, even when an external file has the same name.
final class ImageDropWebView: WKWebView {
    weak var coordinator: WebEditorView.Coordinator?

    static func images(from pasteboard: NSPasteboard) -> [URL]? {
        guard let urls = pasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] else { return nil }
        let images = urls.filter { VaultImageIndex.mimeTypes[$0.pathExtension.lowercased()] != nil }
        return images.isEmpty ? nil : images
    }

    private func images(_ sender: NSDraggingInfo) -> [URL]? {
        sender.draggingSource == nil ? Self.images(from: sender.draggingPasteboard) : nil
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        images(sender) == nil ? super.draggingEntered(sender) : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        images(sender) == nil ? super.draggingUpdated(sender) : .copy
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        images(sender) != nil || super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = images(sender) else { return super.performDragOperation(sender) }
        var point = convert(sender.draggingLocation, from: nil)
        if !isFlipped { point.y = bounds.height - point.y }
        return coordinator?.dropImages(urls, at: point) ?? false
    }
}

struct WebEditorView: NSViewRepresentable {
    let store: VaultStore
    let controller: EditorBridgeController
    let themeStyle: AppThemeStyle
    let colorScheme: ColorScheme
    let zoom: Double
    let noteID: String
    let loadGeneration: Int
    let wikiLinks: WikiLinkIndex
    let markdown: String
    let isReadOnly: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(store: store, controller: controller)
    }

    static func configuration(for store: VaultStore) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        let bundleURL = Bundle.main.url(forResource: "EditorBundle", withExtension: nil)
            ?? Bundle.module.url(forResource: "EditorBundle", withExtension: nil)
        if let bundleURL {
            config.setURLSchemeHandler(EditorBundleSchemeHandler(bundleDir: bundleURL), forURLScheme: "notes-editor")
        }
        config.setURLSchemeHandler(
            VaultAssetSchemeHandler(store: store),
            forURLScheme: "notes-vault"
        )
        return config
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = Self.configuration(for: store)
        config.userContentController.add(context.coordinator, name: "notesBridge")
        config.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "saveImages")
        let webView = ImageDropWebView(frame: .zero, configuration: config)
        webView.coordinator = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        webView.navigationDelegate = context.coordinator
        controller.attach(webView: webView)

        if let url = URL(string: "notes-editor://app/index.html") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.configuration.userContentController.removeScriptMessageHandler(forName: "notesBridge")
        nsView.configuration.userContentController.removeScriptMessageHandler(forName: "saveImages", contentWorld: .page)
        coordinator.controller.detach(webView: nsView)
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let coord = context.coordinator
        controller.setWikiLinks(wikiLinks)
        if coord.lastThemeStyle != themeStyle || coord.lastColorScheme != colorScheme {
            coord.lastThemeStyle = themeStyle
            coord.lastColorScheme = colorScheme
            controller.setTheme(style: themeStyle, scheme: colorScheme)
        }
        if coord.lastZoom != zoom {
            coord.lastZoom = zoom
            controller.setZoom(zoom)
        }
        if coord.lastNoteID != noteID || coord.lastLoadGeneration != loadGeneration {
            coord.lastNoteID = noteID
            coord.lastLoadGeneration = loadGeneration
            coord.lastReadOnly = isReadOnly
            controller.loadDocument(markdown: markdown, path: noteID, readOnly: isReadOnly, generation: loadGeneration)
        } else if coord.lastReadOnly != isReadOnly {
            coord.lastReadOnly = isReadOnly
            controller.setReadOnly(isReadOnly)
        }
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
        let store: VaultStore
        let controller: EditorBridgeController
        var lastNoteID: String?
        var lastLoadGeneration: Int = -1
        var lastThemeStyle: AppThemeStyle?
        var lastColorScheme: ColorScheme?
        var lastZoom: Double = 0
        var lastReadOnly: Bool?
        private var finderDrops: [String: [URL]] = [:]

        init(store: VaultStore, controller: EditorBridgeController) {
            self.store = store
            self.controller = controller
        }

        func dropImages(_ urls: [URL], at point: CGPoint) -> Bool {
            guard let web = controller.webView, let note = store.selectedNoteID,
                  controller.isReady, !controller.isReadOnly, !store.isSwitchingVault else { return false }
            let token = UUID().uuidString
            finderDrops[token] = urls
            let drop: [String: Any] = ["token": token, "left": point.x, "top": point.y,
                                       "path": note, "generation": store.editorLoadGeneration]
            Task {
                defer { finderDrops[token] = nil }
                do {
                    _ = try await web.callAsyncJavaScript("return await window.notesBridge.dropImages(drop)",
                                                          arguments: ["drop": drop], in: nil, contentWorld: .page)
                } catch {
                    imageError(error.localizedDescription)
                }
            }
            return true
        }

        private func imageError(_ details: String) {
            if store.errorBanner?.retryAction != nil {
                store.showToast("Could not insert images: \(details)")
                return
            }
            store.errorBanner = ErrorBanner(summary: "Could not insert images", details: details, retryAction: nil)
        }

        private func canInsert(_ message: WKScriptMessage, _ body: [String: Any]) -> Bool {
            message.frameInfo.isMainFrame && message.frameInfo.request.url?.scheme == "notes-editor" &&
            message.frameInfo.request.url?.host == "app" &&
            message.webView === controller.webView && controller.isReady &&
            (!controller.isReadOnly || controller.finishingEdits) &&
            !store.isSwitchingVault && store.editorSurfaceMode == .wysiwyg &&
            body["path"] as? String == store.selectedNoteID && body["generation"] as? Int == store.editorLoadGeneration
        }

        func userContentController(
            _ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
            replyHandler: @escaping @MainActor (Any?, String?) -> Void
        ) {
            guard let body = message.body as? [String: Any], canInsert(message, body),
                  let note = store.selectedNoteID else { return replyHandler(nil, nil) }
            let images: [ImageAttachment]
            if let token = body["token"] as? String, let urls = finderDrops.removeValue(forKey: token) {
                images = urls.map(ImageAttachment.file)
            } else if let files = body["files"] as? [[String: String]], !files.isEmpty {
                images = files.map { .upload(name: $0["name"], base64: $0["base64"] ?? "") }
            } else {
                return replyHandler(nil, "No image data received.")
            }
            let vault = store.vaultURL
            Task {
                guard vault == store.vaultURL, canInsert(message, body) else { return replyHandler(nil, nil) }
                do {
                    let links = try await ImageAttachment.save(images, for: note, in: vault)
                    replyHandler(vault == store.vaultURL && canInsert(message, body) ? links : nil, nil)
                } catch {
                    if vault == store.vaultURL, canInsert(message, body) { imageError(error.localizedDescription) }
                    replyHandler(nil, nil)
                }
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any],
                  let type = body["type"] as? String else { return }

            switch type {
            case "ready":
                controller.markReady(from: message.webView)

            case "imageError":
                if canInsert(message, body), let details = body["details"] as? String { imageError(details) }

            case "propertiesExpanded":
                guard canInsert(message, body), let expanded = body["expanded"] as? Bool else { return }
                controller.propertiesExpanded = expanded

            case "editProperties":
                guard canInsert(message, body), !controller.isReadOnly, store.selectedNoteID != nil else { return }
                store.toggleEditorSurfaceMode()

            case "tableSelection":
                guard canInsert(message, body), !controller.isReadOnly, let path = store.selectedNoteID,
                      let includesHeader = body["includesHeader"] as? Bool,
                      let rows = body["rows"] as? Int, let columns = body["columns"] as? Int else { return }
                controller.tableSelection = (body["id"] as? String).map {
                    TableSelection(path: path, generation: store.editorLoadGeneration, id: $0,
                                   includesHeader: includesHeader, rows: rows, columns: columns)
                }

            case "flushed":
                guard let rawID = body["id"] as? String, let id = UUID(uuidString: rawID) else { return }
                controller.finishFlush(id, success: true)

            case "documentLoaded":
                guard message.webView === controller.webView,
                      body["path"] as? String == store.selectedNoteID,
                      body["generation"] as? Int == store.editorLoadGeneration else { return }
                store.updateInspectorMetrics(
                    headings: Self.parseHeadings(body["headings"]),
                    wordCount: body["wordCount"] as? Int,
                    lineCount: body["lineCount"] as? Int
                )
                store.scrollToPendingHeading()

            case "contentChanged":
                guard let path = body["path"] as? String,
                      let generation = body["generation"] as? Int,
                      let markdown = body["markdown"] as? String else { return }
                store.handleWebEditorContentChanged(
                    path: path,
                    markdown: markdown,
                    headings: Self.parseHeadings(body["headings"]),
                    wordCount: body["wordCount"] as? Int,
                    lineCount: body["lineCount"] as? Int,
                    generation: generation,
                    verified: canInsert(message, body) ? body["verified"] as? Bool : nil
                )

            case "openWikiLink", "openMarkdownLink":
                guard message.webView === controller.webView, !store.isSwitchingVault,
                      body["path"] as? String == store.selectedNoteID,
                      body["generation"] as? Int == store.editorLoadGeneration,
                      let target = body["target"] as? String else { return }
                if type == "openWikiLink" {
                    store.openWikiLink(target, heading: body["heading"] as? String)
                } else {
                    store.openMarkdownLink(target) { NSWorkspace.shared.open($0) }
                }

            case "copyText":
                if let text = body["text"] as? String {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }

            default:
                break
            }
        }

        private static func parseHeadings(_ raw: Any?) -> [NoteHeading] {
            guard let list = raw as? [[String: Any]] else { return [] }
            return list.compactMap { item in
                guard let level = item["level"] as? Int,
                      let text = item["text"] as? String,
                      let index = item["index"] as? Int else { return nil }
                return NoteHeading(id: index, level: level, text: text, index: index)
            }
        }
    }
}
