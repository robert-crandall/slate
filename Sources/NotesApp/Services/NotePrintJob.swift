import AppKit
import WebKit

extension VaultStore {
    var canPrintNote: Bool {
        selectedNote != nil && !isSwitchingVault && !isPrintingNote &&
            (editorSurfaceMode == .source || editorController.isReady)
    }

    func printNote(in window: NSWindow) {
        guard canPrintNote else { return }
        isPrintingNote = true
        Task {
            defer { isPrintingNote = false }
            let job = NotePrintJob(store: self)
            do {
                let operation = try await job.prepare()
                guard window.isVisible, !window.isMiniaturized, window.isKeyWindow else { return }
                await job.present(operation, in: window)
            } catch is CancellationError {
                // The user left the note while its snapshot was loading.
            } catch {
                showToast("Could not print note: \(error.localizedDescription)")
            }
        }
    }
}

@MainActor
final class NotePrintJob: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private let store: VaultStore
    let webView: WKWebView
    private var loading: CheckedContinuation<Void, Error>?
    private var printing: CheckedContinuation<Void, Never>?

    init(store: VaultStore) {
        self.store = store
        // Share only the resource handlers, never the live editor's save/message channels.
        let config = WebEditorView.configuration(for: store)
        config.preferences.shouldPrintBackgrounds = true
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 760, height: 900), configuration: config)
        super.init()
        webView.navigationDelegate = self
    }

    func prepare(printInfo: NSPrintInfo = .shared) async throws -> NSPrintOperation {
        guard let note = store.selectedNote, !store.isSwitchingVault else { throw CancellationError() }
        let generation = store.editorLoadGeneration
        let vault = store.vaultURL
        let mode = store.editorSurfaceMode
        let identity: [String: Any] = ["path": note.id, "generation": generation]
        var payload = identity
        switch mode {
        case .source:
            payload["markdown"] = store.editorText
        case .wysiwyg:
            guard let editor = store.editorController.webView, store.editorController.isReady,
                  let doc = try await editor.callAsyncJavaScript(
                    "return window.notesBridge.printSnapshot(path, generation)",
                    arguments: identity, in: nil, contentWorld: .page
                  ) as? [String: Any], editor === store.editorController.webView else { throw CancellationError() }
            payload["doc"] = doc
        }

        func checkSelection() throws {
            guard !store.isSwitchingVault, store.vaultURL == vault, store.selectedNoteID == note.id,
                  store.editorLoadGeneration == generation, store.editorSurfaceMode == mode else {
                throw CancellationError()
            }
        }
        try await loadEditor()
        try checkSelection()
        _ = try await webView.callAsyncJavaScript(
            "await window.notesBridge.renderPrint(payload)", arguments: ["payload": payload],
            in: nil, contentWorld: .page
        )
        try checkSelection()
        let operation = webView.printOperation(with: printInfo)
        operation.jobTitle = note.title
        // WebKit creates a separate print view with an empty frame offscreen.
        operation.view?.frame = webView.bounds
        return operation
    }

    private func loadEditor() async throws {
        // Navigation can finish before the editor module has installed the bridge.
        let messages = webView.configuration.userContentController
        messages.add(self, name: "notesBridge")
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            finishLoading(.failure(URLError(.timedOut)))
        }
        defer {
            timeout.cancel()
            messages.removeScriptMessageHandler(forName: "notesBridge")
        }
        try await withCheckedThrowingContinuation { continuation in
            loading = continuation
            webView.load(URLRequest(url: URL(string: "notes-editor://app/index.html?print")!))
        }
    }

    private func finishLoading(_ result: Result<Void, Error>) {
        loading?.resume(with: result)
        loading = nil
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any],
              body["type"] as? String == "ready" else { return }
        finishLoading(.success(()))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishLoading(.failure(error))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishLoading(.failure(error))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishLoading(.failure(WKError(.webContentProcessTerminated)))
    }

    func present(_ operation: NSPrintOperation, in window: NSWindow) async {
        await withCheckedContinuation { continuation in
            printing = continuation
            operation.runModal(for: window, delegate: self, didRun: #selector(didPrint), contextInfo: nil)
        }
        withExtendedLifetime((self, operation)) {}
    }

    @objc private nonisolated func didPrint(_ operation: NSPrintOperation, success: Bool, context: UnsafeMutableRawPointer?) {
        Task { @MainActor in
            printing?.resume()
            printing = nil
        }
    }
}
