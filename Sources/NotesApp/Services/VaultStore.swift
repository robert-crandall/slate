import Foundation
import AppKit
import CryptoKit
import Observation

struct SidebarScrollRequest: Equatable {
    let id = UUID()
    let folderID: String

    var rootFolderID: String {
        let parts = folderID.split(separator: "/").map(String.init)
        if parts.first == "_archive", parts.count >= 2 {
            return "_archive/\(parts[1])"
        }
        return parts.first ?? folderID
    }
}

struct RenameNoteTarget: Equatable {
    let vaultURL: URL
    let relativePath: String
    let initialTitle: String
}

struct RenameFolderTarget: Equatable {
    let vaultURL: URL
    let folderPath: String
    let initialName: String
}

struct NewNoteInFolderTarget: Equatable {
    let vaultURL: URL
    let folderPath: String
}

@MainActor
@Observable
final class VaultStore {
    static var defaultLiveVaultURL: URL {
        defaultLiveVaultURL(defaults: .standard)
    }

    private static func defaultLiveVaultURL(defaults: UserDefaults) -> URL {
        if let envPath = ProcessInfo.processInfo.environment["NOTES_VAULT_PATH"], !envPath.isEmpty {
            return URL(fileURLWithPath: (envPath as NSString).expandingTildeInPath)
        }
        if let saved = defaults.string(forKey: "notesapp.vaultPath"), !saved.isEmpty {
            return URL(fileURLWithPath: saved)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Notes")
    }

    var vaultURL: URL {
        didSet {
            guard oldValue.standardizedFileURL != vaultURL.standardizedFileURL else { return }
            saveTask?.cancel()
            sessions.removeAll()
            formattingWarnings.removeAll()
            indexedWrites.removeAll()
            recoveryCopies.removeAll()
            navigationFlush = nil
            allNotes.removeAll()
            wikiLinks = WikiLinkIndex()
            images = VaultImageIndex()
            failedSaveDrafts.removeAll()
            externalChangeNotice = nil
            errorBanner = nil
            clearSelectedNote()
        }
    }
    var vaultName: String { vaultURL.lastPathComponent }
    var allNotes: [NoteItem] = []
    private(set) var wikiLinks = WikiLinkIndex()
    private(set) var images = VaultImageIndex()
    var rootFolders: [FolderNode] = []
    var rootLooseNotes: [NoteItem] = []
    var archivedRootFolders: [FolderNode] = []
    var archivedLooseNotes: [NoteItem] = []
    var archivedNotes: [NoteItem] = []
    var recentNotes: [NoteItem] = []

    var selectedNoteID: String?
    var editorText: String = ""
    var editorSurfaceMode: EditorSurfaceMode = .wysiwyg
    var isPrintingNote = false
    var editorLoadGeneration: Int = 0
    var editorZoom: Double = 1.0 {
        didSet { defaults.set(editorZoom, forKey: "notesapp.editorZoom") }
    }
    var sidebarSection: SidebarSection = .notes {
        didSet {
            reconcileSelectedFolderForCurrentSection()
        }
    }
    var expandedFolders: Set<String> = []

    var showSidebar: Bool = true {
        didSet { defaults.set(showSidebar, forKey: "notesapp.showSidebar") }
    }
    var useThreePaneLayout: Bool = false {
        didSet { defaults.set(useThreePaneLayout, forKey: "notesapp.useThreePaneLayout") }
    }
    var selectedFolderPath: String? = nil
    var sidebarScrollRequest: SidebarScrollRequest? = nil
    var noteListFilterText: String = ""
    var noteListSortOrder: NoteListSortOrder = .modifiedNewest {
        didSet { defaults.set(noteListSortOrder.rawValue, forKey: "notesapp.noteListSortOrder") }
    }
    var showInspector: Bool = false {
        didSet { defaults.set(showInspector, forKey: "notesapp.showInspector") }
    }
    var inspectorTab: InspectorTab = .info
    var showQuickSwitcher: Bool = false
    var renameNoteTarget: RenameNoteTarget? = nil
    var renameFolderTarget: RenameFolderTarget? = nil
    var newNoteInFolderTarget: NewNoteInFolderTarget? = nil
    var newFolderParentPath: String? = nil
    var themeStyle: AppThemeStyle = .quietStudio {
        didSet { defaults.set(themeStyle.rawValue, forKey: "notesapp.themeStyle") }
    }
    var themeMode: AppThemeMode = .system {
        didSet { defaults.set(themeMode.rawValue, forKey: "notesapp.themeMode") }
    }

    var headings: [NoteHeading] = []
    var liveWordCount: Int = 0
    var liveLineCount: Int = 0
    var externalChangeNotice: String?
    var externalChangeDetected: Bool { externalChangeNotice != nil }
    var presentRecoveryNotice: (String) -> Void = { message in
        let alert = NSAlert()
        alert.messageText = "Slate saved separate copies"
        alert.informativeText = message
        alert.runModal()
    }

    var gitStatus: GitStatusSummary = .empty
    var noteHistory: [GitCommitDiff] = []
    var isLoadingHistory: Bool = false
    var isSyncing: Bool = false
    var isSwitchingVault: Bool = false

    var toast: ToastMessage?
    var errorBanner: ErrorBanner?

    let editorController = EditorBridgeController()
    private let defaults: UserDefaults
    private let trashItemHandler: (URL) throws -> URL?
    private let revealInFinderHandler: @MainActor (URL) -> Void
    private let copyToPasteboardHandler: @MainActor (String) -> Void
    private let flushEditorHandler: ((@escaping @MainActor (Bool) -> Void) -> Void)?
    private let flushTimeoutDuration: Duration
    private let exchangeNote: NoteFile.Exchange
    @ObservationIgnored var saveHook: NoteFile.SaveHook?
    private let gitService = GitService()
    private var vaultWatcher: VaultWatcher?
    private var indexedWrites: [String: Data] = [:]
    private var recoveryCopies: Set<FileIdentity> = []
    private var refreshTask: Task<Void, Never>?
    private struct EditingSession {
        var baseline: Data
        var generation: Int
        var recoveryID: String?
        var isRecoveryCopy = false
    }
    // Keep the last open of inactive notes for web messages arriving after navigation.
    private var sessions: [String: EditingSession] = [:]
    private var formattingWarnings: Set<String> = []
    private var saveTask: Task<Void, Never>?
    private var toastDismissTask: Task<Void, Never>?
    private var historyTask: Task<Void, Never>?
    private var activeEditorToggleToken: UUID?
    private var failedSaveDrafts: [String: String] = [:]

    private nonisolated static func defaultTrashItem(at url: URL) throws -> URL? {
        var trashedNSURL: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &trashedNSURL)
        return trashedNSURL as URL?
    }

    private static func defaultRevealInFinder(at url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private static func defaultCopyToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    private func reconcileSelectedFolderForCurrentSection() {
        guard let folder = selectedFolderPath else { return }
        switch sidebarSection {
        case .notes:
            if folder.hasPrefix("_archive/") {
                selectedFolderPath = nil
            }
        case .recent:
            selectedFolderPath = nil
        case .archive:
            if !folder.hasPrefix("_archive/") {
                selectedFolderPath = nil
            }
        }
    }

    var selectedNote: NoteItem? {
        guard let id = selectedNoteID else { return nil }
        return allNotes.first { $0.id == id }
    }

    var activeNoteCount: Int {
        allNotes.count - archivedNotes.count
    }

    var isThreePaneVisible: Bool {
        showSidebar && useThreePaneLayout
    }

    func toggleThreePaneLayout() {
        if showSidebar {
            useThreePaneLayout.toggle()
        } else {
            useThreePaneLayout = true
            showSidebar = true
        }
    }

    var notesForMiddlePane: [NoteItem] {
        let base: [NoteItem]
        switch sidebarSection {
        case .notes:
            let active = allNotes.filter { !$0.isArchived }
            if let folder = selectedFolderPath, !folder.isEmpty {
                let prefix = folder + "/"
                base = active.filter { $0.folderPath == folder || $0.folderPath.hasPrefix(prefix) }
            } else {
                base = active
            }
        case .recent:
            base = recentNotes
        case .archive:
            let archived = allNotes.filter(\.isArchived)
            if let folder = selectedFolderPath, folder.hasPrefix("_archive/") {
                let prefix = folder + "/"
                base = archived.filter { $0.folderPath == folder || $0.folderPath.hasPrefix(prefix) }
            } else {
                base = archived
            }
        }

        switch noteListSortOrder {
        case .modifiedNewest:
            return base.sorted { $0.modifiedAt > $1.modifiedAt }
        case .modifiedOldest:
            return base.sorted { $0.modifiedAt < $1.modifiedAt }
        case .titleAscending:
            return base.sorted { $0.displayTitle.localizedCaseInsensitiveCompare($1.displayTitle) == .orderedAscending }
        }
    }

    var filteredNotesForMiddlePane: [NoteItem] {
        let base = notesForMiddlePane
        let trimmed = noteListFilterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return base }
        return base.filter { note in
            note.displayTitle.localizedCaseInsensitiveContains(trimmed) ||
            note.previewSnippet.localizedCaseInsensitiveContains(trimmed)
        }
    }

    init(
        initialVaultURL: URL? = nil,
        defaults: UserDefaults = .standard,
        startWatching: Bool = true,
        flushTimeout: Duration = .seconds(2),
        flushEditor: ((@escaping @MainActor (Bool) -> Void) -> Void)? = nil,
        exchangeNote: @escaping NoteFile.Exchange = NoteFile.exchange,
        trashItem: @escaping (URL) throws -> URL? = VaultStore.defaultTrashItem,
        revealInFinder: @escaping @MainActor (URL) -> Void = VaultStore.defaultRevealInFinder,
        copyToPasteboard: @escaping @MainActor (String) -> Void = VaultStore.defaultCopyToPasteboard
    ) {
        self.vaultURL = initialVaultURL ?? Self.defaultLiveVaultURL(defaults: defaults)
        self.defaults = defaults
        self.flushTimeoutDuration = flushTimeout
        self.flushEditorHandler = flushEditor
        self.exchangeNote = exchangeNote
        self.trashItemHandler = trashItem
        self.revealInFinderHandler = revealInFinder
        self.copyToPasteboardHandler = copyToPasteboard
        if let rawStyle = defaults.string(forKey: "notesapp.themeStyle"),
           let style = AppThemeStyle(rawValue: rawStyle) {
            self.themeStyle = style
        }
        if let rawMode = defaults.string(forKey: "notesapp.themeMode"),
           let mode = AppThemeMode(rawValue: rawMode) {
            self.themeMode = mode
        }
        let savedZoom = defaults.double(forKey: "notesapp.editorZoom")
        if savedZoom >= 0.8 && savedZoom <= 1.5 {
            self.editorZoom = savedZoom
        }
        if defaults.object(forKey: "notesapp.showSidebar") != nil {
            self.showSidebar = defaults.bool(forKey: "notesapp.showSidebar")
        }
        if defaults.object(forKey: "notesapp.useThreePaneLayout") != nil {
            self.useThreePaneLayout = defaults.bool(forKey: "notesapp.useThreePaneLayout")
        }
        if let rawSort = defaults.string(forKey: "notesapp.noteListSortOrder"),
           let sort = NoteListSortOrder(rawValue: rawSort) {
            self.noteListSortOrder = sort
        }
        if defaults.object(forKey: "notesapp.showInspector") != nil {
            self.showInspector = defaults.bool(forKey: "notesapp.showInspector")
        }
        if startWatching {
            startWatchingVault()
        }
        reloadVault()
    }

    private func startWatchingVault() {
        vaultWatcher?.stop()
        refreshTask?.cancel()
        refreshTask = nil
        let root = vaultURL
        vaultWatcher = VaultWatcher(url: root) { [weak self] paths in
            Task { @MainActor [weak self] in
                guard let self, self.vaultURL == root, self.refreshTask == nil else { return }
                // A single batch can contain our swap and another writer's edit to the same path.
                if let paths, paths.allSatisfy({ path in
                    guard let written = self.indexedWrites[path],
                          let url = try? self.indexedNoteURL(URL(fileURLWithPath: path)) else { return false }
                    return FolderMover.isRegularFile(at: url) && (try? NoteFile.readBytes(url)) == written
                }) { return }
                self.refreshTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled, let self, self.vaultURL == root else { return }
                    self.refreshTask = nil
                    self.reloadVault(autoSelectFallback: self.selectedNoteID != nil || self.allNotes.isEmpty)
                }
            }
        }
    }

    func reloadSelectedNoteFromDisk(autoSelectFallback: Bool = true) {
        guard selectedNoteID != nil else { return }
        flushForNavigation(reloadWithFallback: autoSelectFallback)
    }

    // MARK: - Vault Loading & Indexing

    func reloadVault(autoSelectFallback: Bool = true) {
        reindexVault(autoSelectFallback: autoSelectFallback, checkEditor: true)
    }

    private func reindexVault(
        autoSelectFallback: Bool = true, checkEditor: Bool = false,
        updateLinks: ((inout [NoteItem], WikiLinkIndex, [String], [String], VaultImageIndex) -> Void)? = nil
    ) {
        let rootURL = vaultURL.standardizedFileURL.resolvingSymlinksInPath()
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        let fm = FileManager.default

        var loaded: [NoteItem] = []
        var unreadable: [String] = []
        var files: [String] = []
        let volume = try? rootURL.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        var images = VaultImageIndex(caseSensitive: volume?.volumeSupportsCaseSensitiveNames != false)
        var selectedReadFailed = false
        var activeDirectories: [String] = []
        var archivedDirectories: [String] = []

        if let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [
                .isRegularFileKey,
                .contentModificationDateKey,
                .attributeModificationDateKey,
                .fileSizeKey,
                .isDirectoryKey,
                .isSymbolicLinkKey,
                .isPackageKey
            ],
            options: [.skipsPackageDescendants]
        ) {
            for case let fileURL as URL in enumerator {
                let filePath = fileURL.standardizedFileURL.path
                guard filePath.hasPrefix(rootPrefix) else { continue }
                let rel = String(filePath.dropFirst(rootPrefix.count))
                let components = rel.split(separator: "/").map(String.init)
                let firstComponent = components.first ?? ""
                if FolderMover.isIgnoredTopLevel(firstComponent) ||
                   components.contains(where: { $0.hasPrefix(".slate-copy-") }) {
                    enumerator.skipDescendants()
                    continue
                }

                if rel.hasPrefix("_archive/") {
                    if let dirValues = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey]),
                       dirValues.isDirectory == true {
                        if components.dropFirst().contains(where: { FolderMover.isIgnoredTopLevel($0) }) ||
                           dirValues.isSymbolicLink == true ||
                           dirValues.isPackage == true {
                            enumerator.skipDescendants()
                            continue
                        }
                        archivedDirectories.append(rel)
                        continue
                    }
                } else if let dirValues = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey]),
                          dirValues.isDirectory == true {
                    if firstComponent.lowercased() != "_archive",
                       dirValues.isSymbolicLink != true,
                       dirValues.isPackage != true,
                       !components.contains(where: { $0.hasPrefix(".") || FolderMover.isIgnoredTopLevel($0) }) {
                        activeDirectories.append(rel)
                    }
                    continue
                }

                let ext = fileURL.pathExtension.lowercased()
                let isImage = VaultImageIndex.mimeTypes[ext] != nil
                guard updateLinks != nil || ext == "md" || isImage else { continue }
                guard let values = try? fileURL.resourceValues(forKeys: [
                    .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .attributeModificationDateKey, .fileSizeKey
                ]) else { continue }
                if values.isSymbolicLink == true {
                    // Only Markdown images follow a leaf alias. Never index it as
                    // a note, a wiki embed or a directory to enumerate.
                    if updateLinks != nil, isImage {
                        let target = fileURL.resolvingSymlinksInPath()
                        if target.path.hasPrefix(rootPrefix), FolderMover.isRegularFile(at: target) {
                            files.append(rel)
                        }
                    }
                    continue
                }
                guard values.isRegularFile == true else { continue }
                if updateLinks != nil { files.append(rel) }
                if ext != "md" {
                    guard isImage else { continue }
                    // A replacement can preserve the original file's modification time.
                    images.add(rel, modified: values.attributeModificationDate ?? values.contentModificationDate ?? .distantPast)
                    continue
                }

                let content: String
                do {
                    content = try NoteFile.read(fileURL)
                } catch {
                    // A cached row may predate the editor's direct read.
                    if rel == selectedNoteID { selectedReadFailed = true }
                    if let previous = allNotes.first(where: { $0.id == rel }) {
                        loaded.append(previous)
                    } else {
                        unreadable.append(rel)
                    }
                    errorBanner = ErrorBanner(summary: "Could not read \(rel)", details: error.localizedDescription, retryAction: nil)
                    continue
                }
                let isArchived = rel.hasPrefix("_archive/")
                let dir = (rel as NSString).deletingLastPathComponent
                let title = fileURL.deletingPathExtension().lastPathComponent
                loaded.append(NoteItem(
                    relativePath: rel,
                    title: title,
                    folderPath: dir,
                    isArchived: isArchived,
                    modifiedAt: values.contentModificationDate ?? .distantPast,
                    byteSize: Int64(values.fileSize ?? content.utf8.count),
                    content: content
                ))
            }
        }

        // Do not detach or replace the web view before it has sent its pending edit.
        if checkEditor, !selectedReadFailed, let id = selectedNoteID, let session = sessions[id],
           session.generation == editorLoadGeneration,
           failedSaveDrafts[id] == nil,
           loaded.first(where: { $0.id == id })?.content.utf8.elementsEqual(session.baseline) != true {
            reloadSelectedNoteFromDisk(autoSelectFallback: autoSelectFallback)
            return
        }
        for old in allNotes where failedSaveDrafts[old.id] != nil && !loaded.contains(where: { $0.id == old.id }) {
            loaded.append(old)
        }
        indexedWrites.removeAll()
        loaded.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        let index = WikiLinkIndex(loaded)
        updateLinks?(&loaded, index, unreadable, files, images)
        allNotes = loaded
        wikiLinks = index
        if self.images != images {
            self.images = images
            editorController.refreshImageEmbeds()
        }
        archivedNotes = allNotes.filter(\.isArchived)
            .sorted { $0.modifiedAt > $1.modifiedAt }
        recentNotes = Array(
            allNotes.filter { !$0.isArchived }
                .sorted { $0.modifiedAt > $1.modifiedAt }
                .prefix(40)
        )

        buildFolderTree(
            activeDirectories: activeDirectories,
            archivedDirectories: archivedDirectories
        )

        if let folder = selectedFolderPath, !folder.isEmpty {
            let expectingArchived = folder.hasPrefix("_archive/")
            if !folderExistsInIndex(folder, expectingArchived: expectingArchived) {
                selectedFolderPath = nil
            }
        }

        // Preserve selection if still valid, otherwise optionally fall back to the first sensible note
        if let currentID = selectedNoteID, let match = allNotes.first(where: { $0.id == currentID }) {
            let session = sessions[currentID]
            if !selectedReadFailed, session?.generation != editorLoadGeneration {
                loadEditor(currentID, text: failedSaveDrafts[currentID] ?? match.content)
            } else if !selectedReadFailed, failedSaveDrafts[currentID] == nil,
                      session?.baseline.elementsEqual(editorText.utf8) == true,
                      session?.baseline.elementsEqual(match.content.utf8) != true {
                loadEditor(currentID, text: match.content)
            }
        } else if autoSelectFallback, let firstRecent = recentNotes.first {
            openNote(firstRecent)
        } else if autoSelectFallback, let firstAny = allNotes.first {
            openNote(firstAny)
        } else {
            clearSelectedNote()
        }

        refreshGitStatus()
        if showInspector && inspectorTab == .history {
            refreshSelectedNoteHistory()
        }
    }

    private func buildFolderTree(
        activeDirectories: [String] = [],
        archivedDirectories: [String] = []
    ) {
        let activeTree = Self.buildTree(
            from: allNotes.filter { !$0.isArchived },
            leadingPrefix: nil,
            extraFolderPaths: activeDirectories
        )
        rootFolders = activeTree.folders
        rootLooseNotes = activeTree.looseNotes

        let archivedTree = Self.buildTree(
            from: allNotes.filter(\.isArchived),
            leadingPrefix: "_archive",
            extraFolderPaths: archivedDirectories
        )
        archivedRootFolders = archivedTree.folders
        archivedLooseNotes = archivedTree.looseNotes
    }

    private static func buildTree(
        from notes: [NoteItem],
        leadingPrefix: String?,
        extraFolderPaths: [String] = []
    ) -> (folders: [FolderNode], looseNotes: [NoteItem]) {
        var loose: [NoteItem] = []

        final class Builder {
            let id: String
            let name: String
            var children: [String: Builder] = [:]
            var notes: [NoteItem] = []
            init(id: String, name: String) {
                self.id = id
                self.name = name
            }
            func toNode() -> FolderNode {
                FolderNode(
                    id: id,
                    name: name,
                    subfolders: children.values
                        .map { $0.toNode() }
                        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending },
                    notes: notes.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
                )
            }
        }

        let root = Builder(id: "", name: "")

        func ensureFolderNode(for folderPath: String) -> Builder? {
            var parts = folderPath.split(separator: "/").map(String.init)
            if let leadingPrefix, parts.first == leadingPrefix {
                parts.removeFirst()
            }
            guard !parts.isEmpty else { return nil }
            var current = root
            var accPath = leadingPrefix ?? ""
            for part in parts {
                accPath = accPath.isEmpty ? part : "\(accPath)/\(part)"
                if let existing = current.children[part] {
                    current = existing
                } else {
                    let next = Builder(id: accPath, name: part)
                    current.children[part] = next
                    current = next
                }
            }
            return current
        }

        for folderPath in extraFolderPaths {
            _ = ensureFolderNode(for: folderPath)
        }

        for note in notes {
            if let folder = ensureFolderNode(for: note.folderPath) {
                folder.notes.append(note)
            } else {
                loose.append(note)
            }
        }

        let sortedLoose = loose.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        let sortedFolders = root.children.values
            .map { $0.toNode() }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return (sortedFolders, sortedLoose)
    }

    // MARK: - Selection & Navigation

    struct NoteLink {
        let target: String
        let heading: String?
        let preferSlug: Bool
    }

    @ObservationIgnored private weak var navigationFlush: FlushGate?
    @ObservationIgnored private var pendingHeading: (path: String, generation: Int, heading: String, preferSlug: Bool)?

    private func flushForNavigation(
        reloadWithFallback: Bool? = nil, openSelection: (@MainActor () -> Void)? = nil
    ) {
        if let navigationFlush, !navigationFlush.completed {
            if let reloadWithFallback { navigationFlush.reloadWithFallback = reloadWithFallback }
            if let openSelection { navigationFlush.openSelection = openSelection }
            return
        }
        let gate = FlushGate()
        gate.reloadWithFallback = reloadWithFallback
        gate.openSelection = openSelection
        navigationFlush = gate
        withFlushedEdits(
            inVaultRoot: vaultURL, operationName: openSelection == nil ? "reloading the note" : "opening a note",
            purpose: .navigation, gate: gate
        ) { [weak self] in
            self?.applyNavigation(gate)
        }
    }

    private func applyNavigation(_ gate: FlushGate) {
        gate.openSelection?()
        if let fallback = gate.reloadWithFallback {
            reindexVault(autoSelectFallback: fallback)
        }
    }

    func selectNote(
        _ note: NoteItem,
        expandAncestors shouldExpandAncestors: Bool = true,
        syncThreePaneFolder: Bool = true,
        link: NoteLink? = nil
    ) {
        let reselect = selectedNoteID == note.id
        let open: @MainActor () -> Void = { [weak self] in
            guard let self, !reselect || self.selectedNoteID == note.id else { return }
            self.openNote(note, expandAncestors: shouldExpandAncestors, syncThreePaneFolder: syncThreePaneFolder,
                          linkTarget: link?.target)
            guard let link, !reselect || link.heading != nil, self.selectedNoteID == note.id else { return }
            self.pendingHeading = (note.id, self.editorLoadGeneration, link.heading ?? "", link.preferSlug)
            if reselect { self.scrollToPendingHeading() }
        }
        if navigationFlush?.completed == false || (!reselect && editorController.canFlush) {
            flushForNavigation(openSelection: open)
        } else {
            flushPendingSave()
            open()
        }
    }

    func scrollToPendingHeading() {
        guard let jump = pendingHeading else { return }
        pendingHeading = nil
        guard jump.path == selectedNoteID, jump.generation == editorLoadGeneration else { return }
        editorController.scrollToHeading(jump.heading, preferSlug: jump.preferSlug, path: jump.path, generation: jump.generation)
    }

    private func loadEditor(_ id: String, text: String) {
        selectedNoteID = id
        editorText = text
        editorLoadGeneration += 1
        if failedSaveDrafts[id] != nil {
            sessions[id]?.generation = editorLoadGeneration
        } else {
            sessions[id] = EditingSession(baseline: Data(text.utf8), generation: editorLoadGeneration)
        }
        headings = []
        liveWordCount = text.split(whereSeparator: \.isWhitespace).count
        liveLineCount = text.isEmpty ? 0 : text.components(separatedBy: .newlines).count
    }

    private func indexedNoteURL(_ file: URL) throws -> URL? {
        do {
            return try FolderMover.validateExistingAncestors(
                of: file, inside: vaultURL, allowSymlinkLeaf: true, forIndexedNote: true
            )
        } catch FolderMoveError.unsafeSymlinkAncestor, FolderMoveError.typeConflict {
            return nil
        }
    }

    private func eventPath(for url: URL) -> String {
        (try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath) ?? url.path
    }

    private func readIndexedNote(_ id: String, forLink: Bool) throws -> String {
        let file = vaultURL.appendingPathComponent(id)
        guard file.pathExtension.lowercased() == "md" else { throw FolderMoveError.invalidPath(id) }
        guard allNotes.contains(where: { $0.id == id }) else {
            if forLink { throw CocoaError(.fileReadNoSuchFile) }
            throw FolderMoveError.invalidPath(id)
        }
        let unavailable = FolderMoveError.sourceNotRegularFile(id)
        guard let url = try indexedNoteURL(file) else { throw unavailable }
        if forLink {
            // Keep missing-file errors distinct from other failures when following a link.
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw unavailable }
        } else if !FolderMover.isRegularFile(at: url) {
            throw unavailable
        }
        // The editor's direct read can differ from our last write even within one watcher batch.
        indexedWrites.removeValue(forKey: eventPath(for: url))
        return try NoteFile.read(url)
    }

    private func openNote(
        _ note: NoteItem,
        expandAncestors shouldExpandAncestors: Bool = true,
        syncThreePaneFolder: Bool = true,
        linkTarget: String? = nil
    ) {
        // Reselecting the active row should not reload the editor and clear undo history.
        if selectedNoteID != note.id {
            do {
                let text = try failedSaveDrafts[note.id] ?? readIndexedNote(note.id, forLink: linkTarget != nil)
                loadEditor(note.id, text: text)
            } catch {
                let cocoaCode = (error as? CocoaError)?.code
                if let linkTarget, cocoaCode == .fileReadNoSuchFile || cocoaCode == .fileNoSuchFile ||
                    (error as? POSIXError)?.code == .ENOENT {
                    showToast("Note not found: \"\(linkTarget)\"")
                    return
                }
                errorBanner = ErrorBanner(summary: "Could not open \(note.id)", details: error.localizedDescription, retryAction: nil)
                return
            }
        }
        if shouldExpandAncestors {
            expandAncestors(of: note)
        }
        if syncThreePaneFolder && useThreePaneLayout {
            if sidebarSection == .notes && !note.isArchived,
               let folder = selectedFolderPath, !folder.isEmpty {
                let prefix = folder + "/"
                if note.folderPath != folder && !note.folderPath.hasPrefix(prefix) {
                    selectedFolderPath = note.folderPath.isEmpty ? nil : note.folderPath
                }
            } else if sidebarSection == .archive && note.isArchived,
                      let folder = selectedFolderPath, !folder.isEmpty {
                let prefix = folder + "/"
                if note.folderPath != folder && !note.folderPath.hasPrefix(prefix) {
                    selectedFolderPath = (note.folderPath == "_archive" || note.folderPath.isEmpty) ? nil : note.folderPath
                }
            }
        }
        if showInspector && inspectorTab == .history {
            refreshSelectedNoteHistory()
        }
    }

    private func clearSelectedNote() {
        historyTask?.cancel()
        historyTask = nil
        selectedNoteID = nil
        editorText = ""
        headings = []
        liveWordCount = 0
        liveLineCount = 0
        noteHistory = []
        isLoadingHistory = false
    }

    private func adjacentReplacementNoteID(forDeleting note: NoteItem) -> String? {
        let candidates: [NoteItem]
        if useThreePaneLayout {
            candidates = filteredNotesForMiddlePane
        } else {
            switch sidebarSection {
            case .recent:
                candidates = recentNotes
            case .notes:
                guard !note.isArchived else { return nil }
                candidates = allNotes.filter { !$0.isArchived && $0.folderPath == note.folderPath }
            case .archive:
                guard note.isArchived else { return nil }
                candidates = allNotes.filter { $0.isArchived && $0.folderPath == note.folderPath }
            }
        }

        guard let index = candidates.firstIndex(where: { $0.id == note.id }) else {
            return nil
        }
        if candidates.indices.contains(index + 1) {
            return candidates[index + 1].id
        }
        if index > 0 {
            return candidates[index - 1].id
        }
        return nil
    }

    func updateInspectorMetrics(headings: [NoteHeading], wordCount: Int?, lineCount: Int?) {
        self.headings = headings
        if let wordCount { self.liveWordCount = wordCount }
        if let lineCount { self.liveLineCount = lineCount }
    }

    private enum RecoveryTarget {
        case note(String), stale, ambiguous
    }

    private func recoveryTarget(for path: String, generation: Int) -> RecoveryTarget {
        var id = path
        var visited = Set<String>()
        while visited.insert(id).inserted {
            guard let session = sessions[id] else { return id == path ? .stale : .ambiguous }
            guard session.generation == generation else { return .stale }
            // Ordinary notes accept late saves against their last baseline. Recovery stays with the live editor.
            if session.isRecoveryCopy || session.recoveryID != nil {
                guard generation == editorLoadGeneration, selectedNoteID != nil else { return .stale }
            }
            guard let next = session.recoveryID else { return .note(id) }
            if failedSaveDrafts[id] != nil { return .ambiguous }
            id = next
        }
        return .ambiguous
    }

    func handleWebEditorContentChanged(
        path: String, markdown: String, headings: [NoteHeading], wordCount: Int?, lineCount: Int?,
        generation: Int? = nil, verified: Bool? = nil
    ) {
        guard let generation = generation ?? sessions[path]?.generation else { return }
        let id: String
        switch recoveryTarget(for: path, generation: generation) {
        case .stale:
            return
        case .ambiguous:
            // Anchor the draft to its source until persistText selects the new exclusive copy.
            selectedNoteID = path
            id = path
        case .note(let target):
            id = target
        }
        if id == selectedNoteID {
            if verified == false, generation == editorLoadGeneration, toast?.undoAction == nil,
               formattingWarnings.insert(id).inserted {
                showToast("Some formatting may change when you reopen this note.")
            }
            self.headings = headings
            if let wordCount { self.liveWordCount = wordCount }
            if let lineCount { self.liveLineCount = lineCount }
            guard sessions[id]?.recoveryID != nil || !markdown.utf8.elementsEqual(editorText.utf8) else { return }
            editorText = markdown
        }
        persistText(markdown, forNoteID: id)
    }

    var backlinksForSelectedNote: [NoteItem] {
        guard let target = selectedNote else { return [] }
        return allNotes.filter { note in
            guard !note.isArchived, note.id != target.id else { return false }
            return wikiLinks.links(to: target.id, in: note.content)
        }
    }

    func toggleEditorSurfaceMode() {
        guard activeEditorToggleToken == nil else { return }
        if editorSurfaceMode == .wysiwyg {
            let token = UUID()
            let generation = editorLoadGeneration
            activeEditorToggleToken = token
            editorController.setReadOnly(true, finishingEdits: true)
            let timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self, self.activeEditorToggleToken == token else { return }
                self.activeEditorToggleToken = nil
                self.editorController.setReadOnly(false)
                self.showToast("Timed out saving editor changes; try switching to Markdown again.")
            }
            editorController.flushSave { [weak self] flushed in
                timeoutTask.cancel()
                guard let self, self.activeEditorToggleToken == token else { return }
                self.activeEditorToggleToken = nil
                guard flushed else {
                    self.editorController.setReadOnly(false)
                    self.showToast("Could not flush unsaved edits before switching to Markdown.")
                    return
                }
                self.flushPendingSave()
                // The toggle already flushed this document. Detaching WebKit can fail the pending reload.
                if let gate = self.navigationFlush, !gate.completed, gate.reloadWithFallback != nil,
                   !self.isSwitchingVault, generation == self.editorLoadGeneration,
                   self.isCurrentEditor(for: gate) {
                    gate.completed = true
                    self.applyNavigation(gate)
                }
                self.switchEditor(to: .source)
            }
        } else {
            flushPendingSave()
            switchEditor(to: .wysiwyg)
        }
    }

    private func switchEditor(to mode: EditorSurfaceMode) {
        editorSurfaceMode = mode
        editorLoadGeneration += 1
        if let id = selectedNoteID {
            sessions[id]?.generation = editorLoadGeneration
        }
    }

    func expandAncestors(of note: NoteItem) {
        expandFolderAncestors(of: note.folderPath)
    }

    func jumpToFolder(_ folderID: String) {
        let isArchivedTarget = folderID.hasPrefix("_archive/")
        let targetID = resolveIndexedFolderPath(folderID, expectingArchived: isArchivedTarget) ?? folderID
        showSidebar = true
        sidebarSection = isArchivedTarget ? .archive : .notes
        expandFolderAncestors(of: targetID)
        if useThreePaneLayout {
            selectedFolderPath = targetID
        }
        sidebarScrollRequest = SidebarScrollRequest(folderID: targetID)
    }

    func jumpToArchiveSection() {
        showSidebar = true
        sidebarSection = .archive
        selectedFolderPath = nil
        sidebarScrollRequest = nil
    }

    func consumeSidebarScrollRequest(_ id: UUID) {
        if sidebarScrollRequest?.id == id {
            sidebarScrollRequest = nil
        }
    }

    private func expandFolderAncestors(of folderPath: String) {
        let crumbs = FolderBreadcrumb.breadcrumbs(
            forFolderPath: folderPath,
            isArchived: folderPath == "_archive" || folderPath.hasPrefix("_archive/")
        )
        expandedFolders.formUnion(crumbs.map(\.id))
    }

    func openWikiLink(_ rawTarget: String, heading: String? = nil) {
        let parts = rawTarget.prefix { $0 != "|" }.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let target = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let section = heading ?? (parts.count == 2 ? String(parts[1]) : nil)
        guard !target.isEmpty || section != nil else { return }
        let id = target.isEmpty ? selectedNoteID : wikiLinks.resolve(target)
        openLinkedNote(id, link: NoteLink(target: target, heading: section, preferSlug: false))
    }

    func openMarkdownLink(_ href: String, openExternal: (URL) -> Void) {
        guard let url = URL(string: href) else { return }
        guard url.scheme == nil, !href.hasPrefix("//") else {
            openExternal(url)
            return
        }
        let parts = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let rawPath = String(parts[0].prefix { $0 != "?" })
        let path = rawPath.removingPercentEncoding ?? rawPath
        guard path.lowercased().hasSuffix(".md") || href.hasPrefix("#") else {
            openExternal(url)
            return
        }
        guard let source = selectedNoteID else { return }
        let heading = parts.dropFirst().first.map { $0.removingPercentEncoding ?? String($0) }
        let base = path.hasPrefix("/") ? "" : source
        let id = path.isEmpty ? source : VaultImageIndex.relativePath(path, from: base)
        openLinkedNote(id, link: NoteLink(target: path, heading: heading, preferSlug: true))
    }

    private func openLinkedNote(_ id: String?, link: NoteLink) {
        guard let id, let note = allNotes.first(where: { $0.id == id }) else {
            showToast("Note not found: \"\(link.target)\"")
            return
        }
        selectNote(note, link: link)
    }

    // MARK: - Editing & Auto-save

    private func discardRevertedDraft(for noteID: String) {
        guard failedSaveDrafts.removeValue(forKey: noteID) != nil else { return }
        if errorBanner?.failedDraftID == noteID { errorBanner = nil }
        // The draft may have kept a deleted note indexed. Flush pending edits before replacing it.
        reloadVault(autoSelectFallback: selectedNoteID != nil)
    }

    func updateEditorText(_ newText: String) {
        guard !newText.utf8.elementsEqual(editorText.utf8) else { return }
        editorText = newText

        guard let noteID = selectedNoteID else { return }
        if let session = sessions[noteID], session.recoveryID == nil, session.baseline.elementsEqual(newText.utf8) {
            saveTask?.cancel()
            saveTask = nil
            discardRevertedDraft(for: noteID)
            return
        }

        saveTask?.cancel()
        let generation = editorLoadGeneration
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self, self.selectedNoteID == noteID,
                  self.editorLoadGeneration == generation else { return }
            self.flushPendingSave()
        }
    }

    @discardableResult
    func flushPendingSave() -> Bool {
        saveTask?.cancel()
        saveTask = nil
        guard let id = selectedNoteID else { return true }
        return persistText(editorText, forNoteID: id)
    }

    func flushAllDrafts() -> Bool {
        var saved = flushPendingSave()
        for (id, draft) in failedSaveDrafts where id != selectedNoteID {
            if !persistText(draft, forNoteID: id) { saved = false }
        }
        return saved
    }

    func flushDraftsBeforeLeaving() -> Bool {
        let saved = flushAllDrafts()
        // The web flush can already have saved a copy before its acknowledgement arrives.
        if let notice = externalChangeNotice {
            externalChangeNotice = nil
            presentRecoveryNotice("\(vaultURL.path)\n\n\(notice)")
        }
        return saved
    }

    private func reportRecovery(_ message: String) {
        externalChangeNotice = [externalChangeNotice, message].compactMap { $0 }.joined(separator: "\n")
    }

    @discardableResult
    private func persistText(_ text: String, forNoteID noteID: String) -> Bool {
        let fileURL = vaultURL.appendingPathComponent(noteID)
        let data = Data(text.utf8)
        do {
            guard let session = sessions[noteID] else { throw CocoaError(.fileReadUnknown) }
            // A broken redirect can only preserve a live edit in a new copy, even on undo or retry.
            if session.recoveryID == nil && data == session.baseline {
                discardRevertedDraft(for: noteID)
                return true
            }
            let destination = session.recoveryID == nil ? try indexedNoteURL(fileURL) : nil
            let preWriteIdentity = destination.flatMap(FileIdentity.capture(at:))
            var recoveryIdentity = preWriteIdentity.flatMap { recoveryCopies.contains($0) ? $0 : nil }
            let result = try destination.map { url in
                try NoteFile.save(
                    data, to: url, in: vaultURL, expected: session.baseline, recoveryIdentity: &recoveryIdentity,
                    exchange: exchangeNote, hook: saveHook
                )
            } ?? .conflict
            switch result {
            case .saved:
                break
            case .displaced(let copy):
                reportRecovery("While saving \(noteID), Slate kept the previous version beside it as \(copy.lastPathComponent).")
            case .failedRecovery(let backup, let error):
                reportRecovery("Slate couldn't restore the previous version of \(noteID). It is at \(backup.path).")
                throw error
            case .conflict, .unsupportedSwap:
                let copyID = try createConflictCopy(data, for: noteID, at: fileURL)
                sessions[noteID]?.recoveryID = copyID
                sessions[copyID] = EditingSession(baseline: data, generation: session.generation, isRecoveryCopy: true)
                failedSaveDrafts.removeValue(forKey: noteID)
                if case .unsupportedSwap = result {
                    reportRecovery("This volume doesn't support atomic swaps. Slate left \(noteID) unchanged and saved your edits in \(copyID).")
                } else {
                    reportRecovery("\(noteID) changed or was deleted. Slate saved your edits in \(copyID).")
                }
                if selectedNoteID == noteID {
                    selectedNoteID = copyID
                    reindexVault()
                }
                return true
            }
            if let preWriteIdentity, let recoveryIdentity {
                recoveryCopies.remove(preWriteIdentity)
                recoveryCopies.insert(recoveryIdentity)
            }
            sessions[noteID]?.baseline = data
            refreshActiveUndoRenameIdentityIfMatching(fileURL, preWriteIdentity: preWriteIdentity)
            failedSaveDrafts.removeValue(forKey: noteID)
            if let idx = allNotes.firstIndex(where: { $0.id == noteID }) {
                allNotes[idx] = allNotes[idx].replacingContent(text)
                indexedWrites[eventPath(for: fileURL)] = data
                recentNotes = Array(
                    allNotes.filter { !$0.isArchived }
                        .sorted { $0.modifiedAt > $1.modifiedAt }
                        .prefix(40)
                )
            }
            refreshGitStatus()
            if showInspector && inspectorTab == .history {
                refreshSelectedNoteHistory()
            }
            return true
        } catch {
            failedSaveDrafts[noteID] = text
            errorBanner = ErrorBanner(
                summary: error is NoteFile.DirectoryChanged ? "The folder changed. Slate kept your draft." : "Failed to save note",
                details: "WRITE \(fileURL.path)\n\(error.localizedDescription)",
                retryAction: { [weak self, vaultURL] in
                    guard let self, self.vaultURL == vaultURL,
                          let draft = self.failedSaveDrafts[noteID] else { return }
                    if self.selectedNoteID == noteID {
                        self.flushPendingSave()
                    } else {
                        self.persistText(draft, forNoteID: noteID)
                    }
                },
                failedDraftID: noteID
            )
            return false
        }
    }

    private func createConflictCopy(_ data: Data, for noteID: String, at fileURL: URL) throws -> String {
        let stem = fileURL.deletingPathExtension().lastPathComponent
        let name = (stem.utf8.count < 220 ? stem : "Note") + " (Slate conflict).md"
        var reserved = Set(failedSaveDrafts.keys)
        if let selectedNoteID { reserved.insert(selectedNoteID) }

        func create(in directory: URL, folder: String) throws -> String {
            let names = reserved.compactMap { id -> String? in
                let path = id as NSString
                guard path.deletingLastPathComponent.caseInsensitiveCompare(folder) == .orderedSame else { return nil }
                return path.lastPathComponent.lowercased()
            }
            let (fd, parent) = try NoteFile.openDirectory(directory, in: vaultURL)
            defer { close(fd) }
            try saveHook?(.beforeStaging)
            try NoteFile.checkDirectory(fd, at: parent)
            let copy = try NoteFile.create(
                data, at: parent.appendingPathComponent(name), reservedNames: Set(names), directory: fd
            ) {
                self.recoveryCopies.insert($0)
            }
            try NoteFile.checkDirectory(fd, at: parent)
            return folder.isEmpty ? copy.lastPathComponent : "\(folder)/\(copy.lastPathComponent)"
        }

        let folder = (noteID as NSString).deletingLastPathComponent
        if !folder.isEmpty, let validated = try indexedNoteURL(fileURL) {
            let parent = validated.deletingLastPathComponent()
            if FolderMover.isRealDirectory(at: parent) {
                do {
                    return try create(in: parent, folder: folder)
                } catch let error as POSIXError where [.EACCES, .EPERM, .EROFS, .ENOENT].contains(error.code) {
                    // Exclusive creation failed; try the vault root instead.
                } catch let error as CocoaError where error.code == .fileWriteNoPermission ||
                    error.code == .fileWriteVolumeReadOnly || error.code == .fileNoSuchFile {
                    // The folder is no longer writable. Try the vault root without recreating it.
                }
            }
        }
        return try create(in: vaultURL, folder: "")
    }

    func toggleCheckbox(atLineIndex lineIndex: Int) {
        guard let note = selectedNote else { return }
        var lines = editorText.components(separatedBy: "\n")
        guard lines.indices.contains(lineIndex) else { return }
        let line = lines[lineIndex]
        if let range = line.range(of: "- [ ] ") {
            lines[lineIndex] = line.replacingCharacters(in: range, with: "- [x] ")
        } else if let range = line.range(of: "- [x] ") {
            lines[lineIndex] = line.replacingCharacters(in: range, with: "- [ ] ")
        } else if let range = line.range(of: "- [X] ") {
            lines[lineIndex] = line.replacingCharacters(in: range, with: "- [ ] ")
        } else {
            return
        }
        let updated = lines.joined(separator: "\n")
        editorText = updated
        persistText(updated, forNoteID: note.id)
    }

    // MARK: - Create Note (Plain Markdown, no YAML frontmatter)

    func createNote(title rawTitle: String, folder: String = "inbox") {
        let cleanTitle = rawTitle
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
        let finalTitle = cleanTitle.isEmpty ? "Untitled Note" : cleanTitle
        let relPath = folder.isEmpty ? "\(finalTitle).md" : "\(folder)/\(finalTitle).md"
        let desired = vaultURL.appendingPathComponent(relPath)

        withFlushedEdits(
            inVaultRoot: vaultURL, operationName: "creating note \"\(finalTitle)\"", purpose: .creation
        ) { [weak self] in
            guard let self else { return }
            do {
                try FileManager.default.createDirectory(
                    at: desired.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let initialBody = "# \(finalTitle)\n\n"
                let destURL = try NoteFile.create(Data(initialBody.utf8), at: desired)
                let actualRel = folder.isEmpty ? destURL.lastPathComponent : "\(folder)/\(destURL.lastPathComponent)"
                self.reindexVault()
                if let created = self.allNotes.first(where: { $0.id == actualRel }) {
                    self.openNote(created)
                }
                self.showToast("Created \"\(actualRel)\"")
            } catch {
                self.errorBanner = ErrorBanner(
                    summary: "Could not create note",
                    details: "CREATE \(desired.path)\n\(error.localizedDescription)",
                    retryAction: nil
                )
            }
        }
    }

    func promptNewNote(inFolder folderID: String) {
        newNoteInFolderTarget = NewNoteInFolderTarget(vaultURL: vaultURL, folderPath: folderID)
    }

    func createNote(title rawTitle: String, inExistingFolder folderID: String, inVaultRoot expectedVaultRoot: URL? = nil) {
        let vaultRoot = expectedVaultRoot ?? vaultURL
        guard vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else { return }

        if FolderMover.hasDotComponent(folderID) {
            errorBanner = ErrorBanner(
                summary: "Could not create note",
                details: "Creating notes inside hidden folder \"\(folderID)\" is not supported.",
                retryAction: nil
            )
            return
        }

        var trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasSuffix(".md") {
            let stripped = String(trimmed.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty {
                trimmed = stripped
            }
        }
        let finalTitle: String
        if trimmed.isEmpty {
            finalTitle = "Untitled Note"
        } else {
            do {
                finalTitle = try FolderMover.validateSingleName(trimmed, allowReservedArchive: true)
            } catch {
                errorBanner = ErrorBanner(
                    summary: "Invalid note name",
                    details: error.localizedDescription,
                    retryAction: nil
                )
                return
            }
        }

        withFlushedEdits(
            inVaultRoot: vaultRoot,
            operationName: "creating note \"\(finalTitle)\"",
            purpose: .creation
        ) { [weak self] in
            guard let self else { return }
            let folderURL: URL
            do {
                folderURL = try FolderMover.validateFolderPath(folderID, in: vaultRoot, expectingArchived: false)
            } catch {
                self.errorBanner = ErrorBanner(
                    summary: "Could not create note",
                    details: error.localizedDescription,
                    retryAction: nil
                )
                return
            }

            guard FolderMover.isRealDirectory(at: folderURL) else {
                self.reloadVault()
                self.errorBanner = ErrorBanner(
                    summary: "Could not create note",
                    details: "Folder does not exist on disk: \(folderID)",
                    retryAction: nil
                )
                return
            }

            if FolderMover.hasPackageComponent(at: folderURL, inside: vaultRoot) {
                self.errorBanner = ErrorBanner(
                    summary: "Could not create note",
                    details: FolderMoveError.packageNotSupported(folderID).localizedDescription,
                    retryAction: nil
                )
                return
            }

            let desiredURL = folderURL.appendingPathComponent("\(finalTitle).md")
            let canonicalVault = vaultRoot.standardizedFileURL.resolvingSymlinksInPath()
            let vaultPrefix = canonicalVault.path.hasSuffix("/") ? canonicalVault.path : canonicalVault.path + "/"
            let initialData = Data("# \(finalTitle)\n\n".utf8)

            do {
                let destURL = try NoteFile.create(initialData, at: desiredURL)
                let actualRel = destURL.path.hasPrefix(vaultPrefix)
                    ? String(destURL.path.dropFirst(vaultPrefix.count))
                    : "\(folderID)/\(destURL.lastPathComponent)"
                self.reindexVault()
                if let created = self.allNotes.first(where: { $0.id == actualRel }) {
                    self.openNote(created)
                    self.expandAncestors(of: created)
                }
                self.showToast("Created \"\(actualRel)\"")
            } catch {
                self.errorBanner = ErrorBanner(
                    summary: "Could not create note",
                    details: "CREATE \(desiredURL.path)\n\(error.localizedDescription)",
                    retryAction: nil
                )
            }
        }
    }

    // MARK: - Links affected by moves

    private func reindexAfterMove(
        _ paths: [String: String], followingSelection: Bool = true, undo: WikiLinkEdits? = nil
    ) -> WikiLinkEdits {
        let origins = Dictionary(uniqueKeysWithValues: paths.map { ($1, $0) })
        var changes = WikiLinkEdits()
        reindexVault { [self] notes, index, unreadable, files, images in
            // Expand moved files and whole subtrees from the scan, not the
            // watcher cache. A sync may have added descendants before the move.
            var previousPaths = [String: String]()
            var destinations = [String: String]()
            for id in files {
                var path = id
                while !path.isEmpty {
                    if let origin = origins[path] {
                        previousPaths[id] = Self.remapPath(id, from: path, to: origin)
                        break
                    }
                    path = (path as NSString).deletingLastPathComponent
                }
                destinations[images.markdownKey(previousPaths[id] ?? id)] = id
            }
            // Unreadable paths can veto an ambiguous lookup, but aren't
            // destinations the editor can open.
            let moves = Dictionary(uniqueKeysWithValues: notes.compactMap { note in
                previousPaths[note.id].map { ($0, note.id) }
            })
            changes.moves = moves
            formattingWarnings = Set(formattingWarnings.map { moves[$0] ?? $0 })
            let after = WikiLinkEdits.Index(
                notes: unreadable.isEmpty ? index : WikiLinkIndex(notes, unreadable: unreadable),
                images: images
            )
            if followingSelection, let id = selectedNoteID, let moved = moves[id] {
                selectedNoteID = moved
                if failedSaveDrafts[moved] == nil {
                    sessions[moved] = sessions.removeValue(forKey: id)
                }
            }
            // A collision on Undo can break previously valid shorthand. It
            // was never rewritten, so report it rather than changing user text.
            if let undo {
                for (id, targets) in undo.unchanged {
                    for (target, count) in targets where moves[id] == nil || after.notes.resolve(target) != moves[id] {
                        changes.skipped += count
                    }
                }
            }
            let before = WikiLinkEdits.Index(
                notes: WikiLinkIndex(notes, previousPaths: previousPaths, unreadable: unreadable),
                images: images.remapping(previousPaths)
            )
            let roots = Set(paths.keys.map { ($0 as NSString).lastPathComponent.lowercased() })
            let movingImages = previousPaths.keys.contains(where: WikiLinkIndex.isImage)
            var pending = undo?.files ?? [:]
            for i in notes.indices {
                let note = notes[i]
                let id = note.id
                let priorID = previousPaths[id] ?? id
                let receipt = pending.removeValue(forKey: priorID)
                if undo?.failed.contains(priorID) == true { continue }
                var count = receipt?.changedCount ?? 1
                do {
                    let candidate = receipt != nil || changes.isCandidate(
                        note.content, moved: priorID != id, before: before, roots: roots, movingImages: movingImages
                    )
                    let planned = candidate ? try changes.plan(
                        note.content, from: priorID, to: id, before: before, after: after,
                        destinations: destinations, undo: receipt
                    ) : []
                    let edits = planned.filter {
                        !(note.content as NSString).substring(with: $0.range).utf8.elementsEqual($0.text.utf8)
                    }
                    guard !edits.isEmpty else {
                        if undo == nil {
                            // Even a noncandidate may contain a broken link Undo must not adopt.
                            changes.files[id] = .init(written: note.content, planned: planned, changedCount: 0)
                        }
                        continue
                    }
                    count = edits.count
                    changes.failed.insert(id)
                    guard failedSaveDrafts[id] == nil else {
                        changes.skipped += count
                        continue
                    }
                    guard let url = try indexedNoteURL(vaultURL.appendingPathComponent(id)),
                          FolderMover.isRegularFile(at: url) else { throw FolderMoveError.sourceNotRegularFile(id) }
                    let bytes = Data(note.content.utf8)
                    guard try NoteFile.readBytes(url) == bytes else {
                        changes.skipped += count
                        continue
                    }
                    let update = WikiLinkEdits.apply(edits, to: note.content)
                    let data = Data(update.utf8)
                    var recovery: FileIdentity?
                    switch try NoteFile.save(
                        data, to: url, in: vaultURL, expected: bytes, recoveryIdentity: &recovery, exchange: exchangeNote
                    ) {
                    case .saved: break
                    case .displaced(let copy):
                        reportRecovery("While updating links in \(id), Slate kept the previous version at \(copy.path).")
                    case .failedRecovery(let backup, let error):
                        reportRecovery("Slate couldn't restore the previous version of \(id). It is at \(backup.path).")
                        throw error
                    case .conflict, .unsupportedSwap:
                        changes.skipped += count
                        continue
                    }
                    if undo == nil {
                        changes.failed.remove(id)
                        changes.files[id] = .init(written: update, planned: planned, changedCount: count)
                    }
                    notes[i] = note.replacingContent(update)
                    if id == selectedNoteID {
                        // An external revision needs the normal reindex reload,
                        // not splices against the previous editor offsets.
                        guard editorText.utf8.elementsEqual(bytes) else { continue }
                        sessions[id]?.baseline = data
                        editorText = update
                        if editorSurfaceMode == .source {
                            if let view = editorController.sourceView, view.string.utf8.elementsEqual(bytes) {
                                view.reloadMarkdown(editorText, edits: edits)
                            }
                        } else {
                            editorController.applyLinkEdits(markdown: editorText, path: id, generation: editorLoadGeneration)
                        }
                    } else {
                        sessions.removeValue(forKey: id)
                    }
                } catch {
                    changes.failed.insert(id)
                    changes.skipped += count
                    errorBanner = ErrorBanner(summary: "Could not update links in \(id)", details: error.localizedDescription, retryAction: nil)
                }
            }
            changes.skipped += pending.values.reduce(0) { $0 + $1.changedCount }
        }
        return changes
    }

    // MARK: - Rename Note (with 1-click Undo)

    func promptRenameNote(_ note: NoteItem) {
        let stem = URL(fileURLWithPath: note.relativePath).deletingPathExtension().lastPathComponent
        renameNoteTarget = RenameNoteTarget(
            vaultURL: vaultURL,
            relativePath: note.relativePath,
            initialTitle: stem
        )
    }

    func promptRenameSelectedNote() {
        guard let note = selectedNote else { return }
        promptRenameNote(note)
    }

    func renameSelectedNote(to rawNewTitle: String, announceUndo: Bool = true) {
        guard let note = selectedNote else { return }
        renameNote(note, to: rawNewTitle, announceUndo: announceUndo)
    }

    func renameNote(_ note: NoteItem, to rawNewTitle: String, announceUndo: Bool = true) {
        renameNote(
            atRelativePath: note.relativePath,
            to: rawNewTitle,
            inVaultRoot: vaultURL,
            announceUndo: announceUndo
        )
    }

    func renameNote(
        atRelativePath relativePath: String,
        to rawNewTitle: String,
        inVaultRoot vaultRoot: URL,
        announceUndo: Bool = true
    ) {
        guard vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else {
            if !announceUndo {
                showToast("Switch back to \(vaultRoot.lastPathComponent) to undo rename.")
            }
            return
        }

        let oldStem = URL(fileURLWithPath: relativePath).deletingPathExtension().lastPathComponent
        let trimmed = rawNewTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        withFlushedEdits(
            inVaultRoot: vaultRoot,
            operationName: "renaming \"\(oldStem)\"",
            blockingFailedDraftsMatching: { $0.caseInsensitiveCompare(relativePath) == .orderedSame }
        ) { [weak self] in
            guard let self else { return }
            do {
                guard let result = try FolderMover.renameNote(
                    fromRelativePath: relativePath,
                    toTitle: trimmed,
                    in: vaultRoot
                ) else {
                    return
                }

                let links = self.reindexAfterMove([result.fromRelativePath: result.toRelativePath])
                let newStem = URL(fileURLWithPath: result.toRelativePath)
                    .deletingPathExtension()
                    .lastPathComponent
                let renamedURL = vaultRoot.standardizedFileURL.resolvingSymlinksInPath()
                    .appendingPathComponent(result.toRelativePath)
                if announceUndo, let renamedIdentity = FileIdentity.capture(at: renamedURL) {
                    self.activeUndoRenameTarget = (url: renamedURL, identity: renamedIdentity)
                    self.showToast("Renamed to \"\(newStem)\"" + links.suffix, undoLabel: "Undo") { [weak self] in
                        self?.undoSiblingRename(
                            links: links,
                            fromRelativePath: result.toRelativePath,
                            toExactRelativePath: result.fromRelativePath,
                            isDirectory: false,
                            expectedIdentity: renamedIdentity,
                            inVaultRoot: vaultRoot
                        )
                    }
                } else if announceUndo {
                    self.showToast("Renamed to \"\(newStem)\"" + links.suffix)
                } else {
                    self.showToast("Restored name \"\(newStem)\"" + links.suffix)
                }
            } catch {
                self.reindexVault()
                self.errorBanner = ErrorBanner(
                    summary: "Could not rename \"\(oldStem)\"",
                    details: error.localizedDescription,
                    retryAction: nil
                )
            }
        }
    }

    // MARK: - Rename Folder (with 1-click Undo)

    func promptRenameFolder(_ folderID: String) {
        let name = (folderID as NSString).lastPathComponent
        renameFolderTarget = RenameFolderTarget(
            vaultURL: vaultURL,
            folderPath: folderID,
            initialName: name
        )
    }

    func renameFolder(_ folderID: String, to rawNewName: String, announceUndo: Bool = true) {
        renameFolder(
            atRelativePath: folderID,
            to: rawNewName,
            inVaultRoot: vaultURL,
            announceUndo: announceUndo
        )
    }

    func renameFolder(
        atRelativePath folderID: String,
        to rawNewName: String,
        inVaultRoot vaultRoot: URL,
        announceUndo: Bool = true
    ) {
        guard vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else {
            if !announceUndo {
                showToast("Switch back to \(vaultRoot.lastPathComponent) to undo rename.")
            }
            return
        }

        let oldName = (folderID as NSString).lastPathComponent
        let trimmed = rawNewName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        withFlushedEdits(
            inVaultRoot: vaultRoot,
            operationName: "renaming folder \"\(oldName)\"",
            blockingFailedDraftsMatching: { Self.folderContains(folderID, path: $0) }
        ) { [weak self] in
            guard let self else { return }
            do {
                guard let result = try FolderMover.renameFolder(
                    fromRelativePath: folderID,
                    toName: trimmed,
                    in: vaultRoot
                ) else {
                    return
                }

                self.remapFolderRenameUIState(from: result.fromRelativePath, to: result.toRelativePath)
                let links = self.reindexAfterMove([result.fromRelativePath: result.toRelativePath])

                let newName = (result.toRelativePath as NSString).lastPathComponent
                let renamedURL = vaultRoot.standardizedFileURL.resolvingSymlinksInPath()
                    .appendingPathComponent(result.toRelativePath)
                if announceUndo, let renamedIdentity = FileIdentity.capture(at: renamedURL) {
                    self.activeUndoRenameTarget = (url: renamedURL, identity: renamedIdentity)
                    self.showToast("Renamed folder to \"\(newName)\"" + links.suffix, undoLabel: "Undo") { [weak self] in
                        self?.undoSiblingRename(
                            links: links,
                            fromRelativePath: result.toRelativePath,
                            toExactRelativePath: result.fromRelativePath,
                            isDirectory: true,
                            expectedIdentity: renamedIdentity,
                            inVaultRoot: vaultRoot
                        )
                    }
                } else if announceUndo {
                    self.showToast("Renamed folder to \"\(newName)\"" + links.suffix)
                } else {
                    self.showToast("Restored folder \"\(newName)\"" + links.suffix)
                }
            } catch {
                self.reindexVault()
                self.errorBanner = ErrorBanner(
                    summary: "Could not rename folder \"\(oldName)\"",
                    details: error.localizedDescription,
                    retryAction: nil
                )
            }
        }
    }

    private var activeUndoRenameTarget: (url: URL, identity: FileIdentity)?

    private func refreshActiveUndoRenameIdentityIfMatching(_ fileURL: URL, preWriteIdentity: FileIdentity?) {
        guard let target = activeUndoRenameTarget else { return }
        let resolvedFile = fileURL.standardizedFileURL.resolvingSymlinksInPath()
        guard target.url.standardizedFileURL.resolvingSymlinksInPath() == resolvedFile else { return }
        guard preWriteIdentity == target.identity else {
            activeUndoRenameTarget = nil
            return
        }
        if let refreshed = FileIdentity.capture(at: resolvedFile) {
            activeUndoRenameTarget = (url: target.url, identity: refreshed)
        }
    }

    private func undoSiblingRename(
        links: WikiLinkEdits,
        fromRelativePath currentRelPath: String,
        toExactRelativePath originalRelPath: String,
        isDirectory: Bool,
        expectedIdentity: FileIdentity,
        inVaultRoot vaultRoot: URL
    ) {
        guard vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else {
            showToast("Switch back to \(vaultRoot.lastPathComponent) to undo rename.")
            return
        }

        let displayName = isDirectory
            ? (originalRelPath as NSString).lastPathComponent
            : URL(fileURLWithPath: originalRelPath).deletingPathExtension().lastPathComponent
        withFlushedEdits(
            inVaultRoot: vaultRoot,
            operationName: "undoing rename for \"\(displayName)\"",
            blockingFailedDraftsMatching: { id in
                isDirectory
                    ? Self.folderContains(currentRelPath, path: id)
                    : id == currentRelPath
            }
        ) { [weak self] in
            guard let self else { return }
            do {
                let currentURL = isDirectory
                    ? try FolderMover.validateFolderPath(currentRelPath, in: vaultRoot)
                    : try FolderMover.validateNotePath(currentRelPath, in: vaultRoot)
                let effectiveExpected: FileIdentity
                if let tracked = self.activeUndoRenameTarget,
                   tracked.url.standardizedFileURL.resolvingSymlinksInPath() == currentURL.standardizedFileURL.resolvingSymlinksInPath() {
                    effectiveExpected = tracked.identity
                } else {
                    effectiveExpected = expectedIdentity
                }
                guard FileIdentity.capture(at: currentURL) == effectiveExpected else {
                    self.reindexVault()
                    self.showToast("Could not undo: \"\(displayName)\" was replaced.")
                    return
                }

                try FolderMover.restoreSiblingRename(
                    fromRelativePath: currentRelPath,
                    toExactRelativePath: originalRelPath,
                    isDirectory: isDirectory,
                    in: vaultRoot
                )
                self.activeUndoRenameTarget = nil

                if isDirectory {
                    self.remapFolderRenameUIState(from: currentRelPath, to: originalRelPath)
                }

                let undone = self.reindexAfterMove([currentRelPath: originalRelPath], undo: links)
                self.showToast((isDirectory ? "Restored folder \"\(displayName)\"" : "Restored name \"\(displayName)\"") + undone.suffix)
            } catch {
                self.reindexVault()
                self.errorBanner = ErrorBanner(
                    summary: "Could not undo rename for \"\(displayName)\"",
                    details: error.localizedDescription,
                    retryAction: nil
                )
            }
        }
    }

    private static func remapPath(_ path: String, from oldPrefix: String, to newPrefix: String) -> String {
        if path == oldPrefix {
            return newPrefix
        }
        if path.hasPrefix(oldPrefix + "/") {
            return newPrefix + String(path.dropFirst(oldPrefix.count))
        }
        return path
    }

    private func remapFolderRenameUIState(from oldFolderPath: String, to newFolderPath: String) {
        if let selected = selectedFolderPath {
            selectedFolderPath = Self.remapPath(selected, from: oldFolderPath, to: newFolderPath)
        }
        expandedFolders = Set(expandedFolders.map { Self.remapPath($0, from: oldFolderPath, to: newFolderPath) })
        if let scrollReq = sidebarScrollRequest {
            let remapped = Self.remapPath(scrollReq.folderID, from: oldFolderPath, to: newFolderPath)
            if remapped != scrollReq.folderID {
                sidebarScrollRequest = SidebarScrollRequest(folderID: remapped)
            }
        }
    }

    // MARK: - Duplicate Note & Folder (with 1-click Undo)

    private struct DuplicateEntryFingerprint: Equatable, Sendable {
        let isDirectory: Bool
        let identity: FileIdentity
        let size: UInt64?
        let modifiedAt: Date?
        let contentDigest: Data?

        static func capture(at url: URL, isDirectory: Bool) -> DuplicateEntryFingerprint? {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let sys = attrs[.systemNumber] as? Int,
                  let num = attrs[.systemFileNumber] as? UInt64 else {
                return nil
            }
            let identity = FileIdentity(systemNumber: sys, fileNumber: num)
            if isDirectory {
                return DuplicateEntryFingerprint(
                    isDirectory: true,
                    identity: identity,
                    size: nil,
                    modifiedAt: nil,
                    contentDigest: nil
                )
            }
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                return nil
            }
            let digest = Data(SHA256.hash(data: data))
            let size = (attrs[.size] as? NSNumber)?.uint64Value
            let modified = attrs[.modificationDate] as? Date
            return DuplicateEntryFingerprint(
                isDirectory: false,
                identity: identity,
                size: size,
                modifiedAt: modified,
                contentDigest: digest
            )
        }
    }

    private struct DuplicateSnapshot: Equatable, Sendable {
        let entries: [String: DuplicateEntryFingerprint]

        static func capture(at url: URL, isFolder: Bool) -> DuplicateSnapshot? {
            guard let rootEntry = DuplicateEntryFingerprint.capture(at: url, isDirectory: isFolder) else {
                return nil
            }
            var entries: [String: DuplicateEntryFingerprint] = [".": rootEntry]
            guard isFolder else {
                return DuplicateSnapshot(entries: entries)
            }
            func walk(_ dirURL: URL, prefix: String) -> Bool {
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: dirURL.path) else {
                    return false
                }
                for name in names {
                    if name == ".DS_Store" { continue }
                    let childURL = dirURL.appendingPathComponent(name)
                    if FolderMover.isSymbolicLink(at: childURL) {
                        return false
                    }
                    let rel = prefix.isEmpty ? name : "\(prefix)/\(name)"
                    if FolderMover.isRealDirectory(at: childURL) {
                        guard let fp = DuplicateEntryFingerprint.capture(at: childURL, isDirectory: true) else {
                            return false
                        }
                        entries[rel] = fp
                        if !walk(childURL, prefix: rel) {
                            return false
                        }
                    } else if FolderMover.isRegularFile(at: childURL) {
                        guard let fp = DuplicateEntryFingerprint.capture(at: childURL, isDirectory: false) else {
                            return false
                        }
                        entries[rel] = fp
                    } else {
                        return false
                    }
                }
                return true
            }
            guard walk(url, prefix: "") else { return nil }
            return DuplicateSnapshot(entries: entries)
        }
    }

    func duplicateSelectedNote() {
        guard let note = selectedNote else { return }
        duplicateNote(note)
    }

    func duplicateNote(_ note: NoteItem) {
        let vaultRoot = vaultURL
        withFlushedEdits(
            inVaultRoot: vaultRoot,
            operationName: "duplicating \"\(note.title)\"",
            blockingFailedDraftsMatching: { $0 == note.relativePath }
        ) { [weak self] in
            guard let self else { return }
            do {
                let result = try FolderMover.duplicateNote(atRelativePath: note.relativePath, in: vaultRoot)
                let copyURL = vaultRoot.standardizedFileURL.resolvingSymlinksInPath()
                    .appendingPathComponent(result.copyRelativePath)
                let copySnapshot = DuplicateSnapshot.capture(at: copyURL, isFolder: false)
                self.reindexVault()

                let copyTitle = URL(fileURLWithPath: result.copyRelativePath)
                    .deletingPathExtension()
                    .lastPathComponent
                if let created = self.allNotes.first(where: { $0.id == result.copyRelativePath }) {
                    self.openNote(created)
                }
                if let copySnapshot {
                    self.showToast("Duplicated \"\(note.title)\"", undoLabel: "Undo") { [weak self] in
                        self?.undoDuplicate(
                            relativePath: result.copyRelativePath,
                            label: copyTitle,
                            isFolder: false,
                            expectedSnapshot: copySnapshot,
                            inVaultRoot: vaultRoot
                        )
                    }
                } else {
                    self.showToast("Duplicated \"\(note.title)\"")
                }
            } catch {
                self.reindexVault()
                self.errorBanner = ErrorBanner(
                    summary: "Could not duplicate \"\(note.title)\"",
                    details: error.localizedDescription,
                    retryAction: nil
                )
            }
        }
    }

    var lastFolderDuplicateTask: Task<Void, Never>?

    func duplicateFolder(_ folderID: String) {
        let vaultRoot = vaultURL
        let folderName = (folderID as NSString).lastPathComponent
        withFlushedEdits(
            inVaultRoot: vaultRoot,
            operationName: "duplicating folder \"\(folderName)\"",
            blockingFailedDraftsMatching: { Self.folderContains(folderID, path: $0) }
        ) { [weak self] in
            guard let self else { return }
            self.lastFolderDuplicateTask = Task { [weak self] in
                let outcome: Result<(FolderDuplicateResult, DuplicateSnapshot?), Error> = await Task.detached(
                    priority: .userInitiated
                ) {
                    do {
                        var copySnapshot: DuplicateSnapshot?
                        let result = try FolderMover.duplicateFolder(
                            atRelativePath: folderID,
                            in: vaultRoot,
                            beforePublish: { stagedURL in
                                copySnapshot = DuplicateSnapshot.capture(at: stagedURL, isFolder: true)
                            }
                        )
                        return .success((result, copySnapshot))
                    } catch {
                        return .failure(error)
                    }
                }.value

                guard let self else { return }
                guard self.vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else { return }
                self.withFlushedEdits(
                    inVaultRoot: vaultRoot,
                    operationName: "finishing folder duplication for \"\(folderName)\""
                ) { [weak self] in
                    guard let self else { return }
                    switch outcome {
                    case .success(let (result, copySnapshot)):
                        self.reindexVault()
                        self.expandFolderAncestors(of: result.copyRelativePath)

                        let copyName = (result.copyRelativePath as NSString).lastPathComponent
                        if let copySnapshot {
                            self.showToast("Duplicated folder \"\(folderName)\"", undoLabel: "Undo") { [weak self] in
                                self?.undoDuplicate(
                                    relativePath: result.copyRelativePath,
                                    label: copyName,
                                    isFolder: true,
                                    expectedSnapshot: copySnapshot,
                                    inVaultRoot: vaultRoot
                                )
                            }
                        } else {
                            self.showToast("Duplicated folder \"\(folderName)\"")
                        }
                    case .failure(let error):
                        self.reindexVault()
                        self.errorBanner = ErrorBanner(
                            summary: "Could not duplicate folder \"\(folderName)\"",
                            details: error.localizedDescription,
                            retryAction: nil
                        )
                    }
                }
            }
        }
    }

    private func undoDuplicate(
        relativePath: String,
        label: String,
        isFolder: Bool,
        expectedSnapshot: DuplicateSnapshot,
        inVaultRoot vaultRoot: URL
    ) {
        guard vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else {
            showToast("Switch back to \(vaultRoot.lastPathComponent) to undo duplicate.")
            return
        }

        withFlushedEdits(
            inVaultRoot: vaultRoot,
            operationName: "undoing duplicate \"\(label)\"",
            blockingFailedDraftsMatching: { id in
                isFolder
                    ? Self.folderContains(relativePath, path: id)
                    : id == relativePath
            }
        ) { [weak self] in
            guard let self else { return }
            if isFolder {
                let targetURL: URL
                do {
                    targetURL = try FolderMover.validateFolderPath(relativePath, in: vaultRoot)
                    guard FolderMover.isRealDirectory(at: targetURL) else {
                        throw FolderMoveError.sourceNotDirectory(relativePath)
                    }
                } catch {
                    self.handleUndoDuplicateError(error, label: label)
                    return
                }

                guard FileIdentity.capture(at: targetURL) == expectedSnapshot.entries["."]?.identity else {
                    self.finishUndoDuplicate(
                        targetURL: targetURL,
                        matchesSnapshot: false,
                        relativePath: relativePath,
                        label: label,
                        isFolder: true
                    )
                    return
                }

                let stagingDir = vaultRoot
                    .appendingPathComponent(".slate-copy-undo-\(UUID().uuidString)", isDirectory: true)
                let stagedURL = stagingDir.appendingPathComponent(targetURL.lastPathComponent, isDirectory: true)
                do {
                    try FileManager.default.createDirectory(
                        at: stagingDir,
                        withIntermediateDirectories: false,
                        attributes: [.posixPermissions: 0o700]
                    )
                    try FileManager.default.moveItem(at: targetURL, to: stagedURL)
                } catch {
                    try? FileManager.default.removeItem(at: stagingDir)
                    self.handleUndoDuplicateError(error, label: label)
                    return
                }

                // Immediately remove staged subtree from UI so notes inside it cannot be selected or edited during verification.
                if let sel = self.selectedNoteID, Self.folderContains(relativePath, path: sel) {
                    self.selectedNoteID = nil
                }
                self.pruneFolderUIState(for: relativePath)
                self.reindexVault(autoSelectFallback: false)

                self.lastFolderDuplicateTask = Task { [weak self] in
                    let matches = await Task.detached(priority: .userInitiated) {
                        let ok = DuplicateSnapshot.capture(at: stagedURL, isFolder: true) == expectedSnapshot
                        if !ok {
                            Self.restoreStagedUndoFolder(
                                stagedURL: stagedURL,
                                originalRelativePath: relativePath,
                                stagingDir: stagingDir,
                                vaultRoot: vaultRoot
                            )
                        }
                        return ok
                    }.value
                    guard let self,
                          self.vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else {
                        if matches {
                            Self.restoreStagedUndoFolder(
                                stagedURL: stagedURL,
                                originalRelativePath: relativePath,
                                stagingDir: stagingDir,
                                vaultRoot: vaultRoot
                            )
                        }
                        return
                    }
                    if matches {
                        do {
                            _ = try self.trashItemHandler(stagedURL)
                            try? FileManager.default.removeItem(at: stagingDir)
                            self.showToast("Removed duplicate \"\(label)\"")
                        } catch {
                            Self.restoreStagedUndoFolder(
                                stagedURL: stagedURL,
                                originalRelativePath: relativePath,
                                stagingDir: stagingDir,
                                vaultRoot: vaultRoot
                            )
                            self.withFlushedEdits(
                                inVaultRoot: vaultRoot,
                                operationName: "undoing duplicate \"\(label)\""
                            ) { [weak self] in
                                self?.handleUndoDuplicateError(error, label: label)
                            }
                        }
                    } else {
                        self.withFlushedEdits(
                            inVaultRoot: vaultRoot,
                            operationName: "undoing duplicate \"\(label)\""
                        ) { [weak self] in
                            self?.reindexVault()
                            self?.showToast("Could not undo: \"\(label)\" was modified or replaced.")
                        }
                    }
                }
                return
            }

            do {
                let targetURL = try FolderMover.validateNotePath(relativePath, in: vaultRoot)
                let matches = DuplicateSnapshot.capture(at: targetURL, isFolder: false) == expectedSnapshot
                self.finishUndoDuplicate(
                    targetURL: targetURL,
                    matchesSnapshot: matches,
                    relativePath: relativePath,
                    label: label,
                    isFolder: false
                )
            } catch {
                self.handleUndoDuplicateError(error, label: label)
            }
        }
    }

    nonisolated private static func restoreStagedUndoFolder(
        stagedURL: URL,
        originalRelativePath: String,
        stagingDir: URL,
        vaultRoot: URL
    ) {
        let fm = FileManager.default
        if FolderMover.itemExists(at: stagedURL) {
            let preferredTarget: URL
            if let validatedOriginal = try? FolderMover.validateFolderPath(originalRelativePath, in: vaultRoot),
               FolderMover.isRealDirectory(at: validatedOriginal.deletingLastPathComponent()) {
                preferredTarget = validatedOriginal
            } else {
                preferredTarget = vaultRoot.appendingPathComponent(stagedURL.lastPathComponent, isDirectory: true)
            }
            let destination = FolderMover.uniqueURL(for: preferredTarget, isDirectory: true)
            do {
                try fm.moveItem(at: stagedURL, to: destination)
            } catch {
                return
            }
        }
        try? fm.removeItem(at: stagingDir)
    }

    private func finishUndoDuplicate(
        targetURL: URL,
        matchesSnapshot: Bool,
        relativePath: String,
        label: String,
        isFolder: Bool
    ) {
        guard matchesSnapshot else {
            reindexVault()
            showToast("Could not undo: \"\(label)\" was modified or replaced.")
            return
        }
        do {
            _ = try trashItemHandler(targetURL)
            if isFolder {
                pruneFolderUIState(for: relativePath)
            } else if selectedNoteID == relativePath {
                selectedNoteID = nil
            }
            reindexVault()
            showToast("Removed duplicate \"\(label)\"")
        } catch {
            handleUndoDuplicateError(error, label: label)
        }
    }

    private func handleUndoDuplicateError(_ error: Error, label: String) {
        reindexVault()
        switch error {
        case FolderMoveError.sourceNotRegularFile, FolderMoveError.sourceNotDirectory:
            showToast("Could not undo: \"\(label)\" was already moved or removed.")
        default:
            errorBanner = ErrorBanner(
                summary: "Could not undo duplicate \"\(label)\"",
                details: error.localizedDescription,
                retryAction: nil
            )
        }
    }

    // MARK: - Reveal in Finder & Copy Relative Path

    func revealSelectedNote() {
        guard let note = selectedNote else { return }
        revealNote(note)
    }

    func revealNote(_ note: NoteItem) {
        do {
            let url = try FolderMover.validateNotePath(note.relativePath, in: vaultURL)
            revealInFinderHandler(url)
        } catch {
            showToast("Could not reveal \"\(note.title)\": file not found.")
        }
    }

    func revealFolder(_ folderID: String) {
        do {
            let url = try FolderMover.validateFolderPath(folderID, in: vaultURL)
            guard FolderMover.isRealDirectory(at: url) else {
                showToast("Could not reveal folder: not found on disk.")
                return
            }
            revealInFinderHandler(url)
        } catch {
            showToast("Could not reveal folder: not found on disk.")
        }
    }

    func copySelectedNoteRelativePath() {
        guard let note = selectedNote else { return }
        copyRelativePath(for: note)
    }

    func copyRelativePath(for note: NoteItem) {
        copyToPasteboardHandler(note.relativePath)
        showToast("Copied path \"\(note.relativePath)\"")
    }

    func copyRelativePath(forFolder folderID: String) {
        copyToPasteboardHandler(folderID)
        showToast("Copied path \"\(folderID)\"")
    }

    // MARK: - Unified Flush Boundary

    private enum FlushPurpose {
        case mutation, creation, navigation
    }

    @MainActor
    private final class FlushGate {
        var completed = false
        var startSelectedID: String?
        var startLoadGen = 0
        var reloadWithFallback: Bool?
        var openSelection: (@MainActor () -> Void)?
    }

    private func isCurrentEditor(for gate: FlushGate) -> Bool {
        guard editorLoadGeneration == gate.startLoadGen else { return false }
        if selectedNoteID == gate.startSelectedID { return true }
        guard let id = gate.startSelectedID,
              case .note(let recoveryID) = recoveryTarget(for: id, generation: gate.startLoadGen) else { return false }
        return selectedNoteID == recoveryID
    }

    private func withFlushedEdits(
        inVaultRoot vaultRoot: URL,
        operationName: String,
        purpose: FlushPurpose = .mutation,
        gate: FlushGate = FlushGate(),
        blockingFailedDraftsMatching matchesDraft: @escaping @MainActor (String) -> Bool = { _ in false },
        recoverFailedDrafts: Bool = false,
        beforeFlush: (@MainActor () -> Void)? = nil,
        action: @escaping @MainActor () -> Void
    ) {
        beforeFlush?()

        let retryWholeOperation: @MainActor (Bool) -> Void = { [weak self] recover in
            guard let self,
                  self.vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else { return }
            if purpose == .navigation {
                self.flushForNavigation(reloadWithFallback: gate.reloadWithFallback, openSelection: gate.openSelection)
                return
            }
            self.withFlushedEdits(
                inVaultRoot: vaultRoot,
                operationName: operationName,
                purpose: purpose,
                blockingFailedDraftsMatching: matchesDraft,
                recoverFailedDrafts: recover,
                beforeFlush: beforeFlush,
                action: action
            )
        }

        let runGuarded: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            guard !self.isSwitchingVault,
                  self.vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else {
                return
            }
            let editing = self.selectedNoteID
            if !self.flushPendingSave() && purpose != .navigation {
                if let existing = self.errorBanner {
                    self.errorBanner = ErrorBanner(
                        summary: existing.summary,
                        details: existing.details,
                        retryAction: { retryWholeOperation(recoverFailedDrafts) }
                    )
                }
                return
            }
            if purpose == .mutation && self.selectedNoteID != editing { return }
            if recoverFailedDrafts {
                var allSaved = true
                for (id, draft) in self.failedSaveDrafts where matchesDraft(id) {
                    if !self.persistText(draft, forNoteID: id) {
                        allSaved = false
                    } else if self.sessions[id]?.recoveryID != nil {
                        return
                    }
                }
                guard allSaved else {
                    if let existing = self.errorBanner {
                        self.errorBanner = ErrorBanner(
                            summary: existing.summary,
                            details: existing.details,
                            retryAction: { retryWholeOperation(true) }
                        )
                    }
                    return
                }
            }

            let blockingKeys = self.failedSaveDrafts.keys.filter(matchesDraft).sorted()
            guard blockingKeys.isEmpty else {
                let failedPaths = blockingKeys.joined(separator: ", ")
                self.errorBanner = ErrorBanner(
                    summary: "Could not start \(operationName): earlier edits failed to save",
                    details: "Unsaved changes for \(failedPaths) could not be written to disk. No files were moved.",
                    retryAction: { retryWholeOperation(true) }
                )
                return
            }
            action()
        }

        let flushClosure: ((@escaping @MainActor (Bool) -> Void) -> Void)?
        let lockRealEditor: Bool
        if let customFlush = flushEditorHandler {
            flushClosure = customFlush
            lockRealEditor = false
        } else if editorController.canFlush {
            flushClosure = { [editorController] completion in
                editorController.flushSave(completion: completion)
            }
            lockRealEditor = true
        } else {
            flushClosure = nil
            lockRealEditor = false
        }

        guard let flushClosure else {
            runGuarded()
            return
        }

        if lockRealEditor {
            editorController.setReadOnly(true, finishingEdits: true)
        }

        gate.startSelectedID = selectedNoteID
        gate.startLoadGen = editorLoadGeneration
        let timeout = flushTimeoutDuration
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, !gate.completed else { return }
            gate.completed = true
            if lockRealEditor {
                self?.editorController.setReadOnly(false)
            }
            self?.errorBanner = ErrorBanner(
                summary: "Timed out saving pending edits before \(operationName)",
                details: "The editor did not finish flushing unsaved changes in time. No files were moved.",
                retryAction: { retryWholeOperation(recoverFailedDrafts) }
            )
        }

        flushClosure { [weak self] flushed in
            guard !gate.completed else { return }
            gate.completed = true
            timeoutTask.cancel()
            defer {
                // A replacement document enables editing when it loads, not
                // while the outgoing document is still visible in WebKit.
                if lockRealEditor, self?.editorLoadGeneration == gate.startLoadGen {
                    self?.editorController.setReadOnly(false)
                }
            }
            guard let self,
                  !self.isSwitchingVault,
                  self.vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else {
                return
            }
            guard flushed else {
                self.errorBanner = ErrorBanner(
                    summary: "Could not save pending edits before \(operationName)",
                    details: "The editor failed to flush unsaved changes. No files were moved.",
                    retryAction: { retryWholeOperation(recoverFailedDrafts) }
                )
                return
            }
            guard self.isCurrentEditor(for: gate) else {
                self.errorBanner = ErrorBanner(
                    summary: "Note changed while saving before \(operationName)",
                    details: "Another note was opened while pending edits were flushing. No files were moved.",
                    retryAction: { retryWholeOperation(recoverFailedDrafts) }
                )
                return
            }
            if purpose == .mutation && self.selectedNoteID != gate.startSelectedID { return }
            runGuarded()
        }
    }

    // MARK: - Move Note (Drag-and-Drop with 1-click Undo)

    var canonicalVaultPath: String {
        vaultURL.standardizedFileURL.resolvingSymlinksInPath().path
    }

    func makeDragItem(for note: NoteItem) -> NoteDragItem {
        NoteDragItem(vaultPath: canonicalVaultPath, noteID: note.id)
    }

    @discardableResult
    func handleNoteDrop(_ items: [NoteDragItem], onto destination: NoteDropDestination) -> Bool {
        let expectedVault = canonicalVaultPath
        guard let item = items.first(where: { $0.vaultPath == expectedVault }),
              let note = allNotes.first(where: { $0.id == item.noteID }) else {
            return false
        }

        switch destination {
        case .notesSection:
            if note.isArchived {
                let restoredFolder: String
                if note.folderPath == "_archive" {
                    restoredFolder = ""
                } else if note.folderPath.hasPrefix("_archive/") {
                    restoredFolder = String(note.folderPath.dropFirst("_archive/".count))
                } else {
                    restoredFolder = ""
                }
                moveNote(note, toFolder: restoredFolder)
                return true
            }
            guard !note.folderPath.isEmpty else { return false }
            moveNote(note, toFolder: "")
            return true

        case .archiveSection:
            if !note.isArchived {
                let archivedFolder = note.folderPath.isEmpty ? "_archive" : "_archive/\(note.folderPath)"
                moveNote(note, toFolder: archivedFolder)
                return true
            }
            guard note.folderPath != "_archive" else { return false }
            moveNote(note, toFolder: "_archive")
            return true

        case .folder(let destinationFolder):
            guard note.folderPath != destinationFolder else { return false }
            moveNote(note, toFolder: destinationFolder)
            return true
        }
    }

    private static func displayLabel(forFolder destinationFolder: String) -> String {
        if destinationFolder.isEmpty {
            return "Vault Root"
        }
        if destinationFolder == "_archive" {
            return "Archive"
        }
        if destinationFolder.hasPrefix("_archive/") {
            let sub = String(destinationFolder.dropFirst("_archive/".count))
            return "Archive / \(sub)"
        }
        return destinationFolder
    }

    func moveNote(_ note: NoteItem, toFolder destinationFolder: String) {
        guard note.folderPath != destinationFolder else { return }
        let vaultRoot = vaultURL

        withFlushedEdits(
            inVaultRoot: vaultRoot,
            operationName: "moving \"\(note.title)\"",
            blockingFailedDraftsMatching: { $0 == note.id }
        ) { [weak self] in
            self?.performNoteMove(note, toFolder: destinationFolder, inVaultRoot: vaultRoot)
        }
    }

    private func performNoteMove(_ note: NoteItem, toFolder destinationFolder: String, inVaultRoot vaultRoot: URL) {
        let prevSelectedID = selectedNoteID
        let wasSelected = (prevSelectedID == note.id)
        let prevSidebarSection = sidebarSection
        let prevSelectedFolder = selectedFolderPath

        do {
            guard let result = try FolderMover.moveNote(
                fromRelativePath: note.relativePath,
                toFolder: destinationFolder,
                in: vaultRoot
            ) else {
                return
            }
            let movedToArchive = result.toRelativePath.hasPrefix("_archive/")
            let links = reindexAfterMove([result.fromRelativePath: result.toRelativePath],
                                         followingSelection: note.isArchived || !movedToArchive)

            let movedNote = allNotes.first(where: { $0.id == result.toRelativePath })
                ?? allNotes.first(where: { $0.id.caseInsensitiveCompare(result.toRelativePath) == .orderedSame })

            var postArchiveSelectedID: String? = nil
            if wasSelected {
                if !note.isArchived && movedToArchive {
                    if useThreePaneLayout,
                       let prevSelectedFolder,
                       let indexed = resolveIndexedFolderPath(prevSelectedFolder, expectingArchived: false) {
                        selectedFolderPath = indexed
                    }
                    selectFallbackNote(inArchivedContext: false)
                    postArchiveSelectedID = selectedNoteID
                } else if note.isArchived && !movedToArchive {
                    sidebarSection = .notes
                    if let movedNote {
                        openNote(movedNote)
                    }
                } else if let movedNote {
                    openNote(movedNote)
                }
                if useThreePaneLayout,
                   prevSelectedFolder != nil,
                   selectedFolderPath == nil,
                   let movedNote,
                   !movedNote.folderPath.isEmpty,
                   movedNote.folderPath != "_archive",
                   movedNote.isArchived == (sidebarSection == .archive) {
                    selectedFolderPath = movedNote.folderPath
                }
            } else if let movedNote {
                expandAncestors(of: movedNote)
            }

            let destLabel = Self.displayLabel(forFolder: destinationFolder)
            let renamedTitle = URL(fileURLWithPath: result.toRelativePath)
                .deletingPathExtension()
                .lastPathComponent
            let renamedSuffix = result.wasRenamed ? " (saved as \"\(renamedTitle)\")" : ""
            showToast("Moved \"\(note.title)\" to \(destLabel)\(renamedSuffix)" + links.suffix, undoLabel: "Undo") { [weak self] in
                self?.undoNoteMove(
                    result,
                    links: links,
                    title: note.title,
                    inVaultRoot: vaultRoot,
                    wasSelected: wasSelected,
                    wasArchived: note.isArchived,
                    postArchiveSelectedID: postArchiveSelectedID,
                    previousSidebarSection: prevSidebarSection,
                    previousFolderPath: prevSelectedFolder
                )
            }
        } catch {
            let isRetryable: Bool
            if let moveError = error as? FolderMoveError {
                switch moveError {
                case .invalidPath, .unsafeSymlinkAncestor, .archiveCaseConflict, .overlappingPaths, .sourceNotRegularFile:
                    isRetryable = false
                default:
                    isRetryable = true
                }
            } else {
                isRetryable = true
            }
            var retryAction: (@MainActor () -> Void)? = nil
            if isRetryable {
                retryAction = { [weak self] in
                    guard let self,
                          self.vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else { return }
                    self.moveNote(note, toFolder: destinationFolder)
                }
            }
            errorBanner = ErrorBanner(
                summary: "Move failed for \"\(note.title)\"",
                details: "MOVE \(note.relativePath) -> \(Self.displayLabel(forFolder: destinationFolder))\n\(error.localizedDescription)",
                retryAction: retryAction
            )
        }
    }

    private func undoNoteMove(
        _ result: NoteMoveResult,
        links: WikiLinkEdits,
        title: String,
        inVaultRoot vaultRoot: URL,
        wasSelected: Bool,
        wasArchived: Bool,
        postArchiveSelectedID: String?,
        previousSidebarSection: SidebarSection,
        previousFolderPath: String?
    ) {
        guard vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else {
            showToast("Switch back to \(vaultRoot.lastPathComponent) to undo.")
            return
        }

        withFlushedEdits(
            inVaultRoot: vaultRoot,
            operationName: "undoing move for \"\(title)\"",
            blockingFailedDraftsMatching: { $0.caseInsensitiveCompare(result.toRelativePath) == .orderedSame }
        ) { [weak self] in
            guard let self else { return }
            let currentlySelectedMovedNote = self.selectedNoteID?.caseInsensitiveCompare(result.toRelativePath) == .orderedSame
            let movedToArchive = result.toRelativePath.hasPrefix("_archive/")
            let stillOnArchiveFallback = wasSelected
                && !wasArchived
                && movedToArchive
                && self.sidebarSection == previousSidebarSection
                && self.selectedNoteID == postArchiveSelectedID
            let shouldRestoreSelection = currentlySelectedMovedNote || stillOnArchiveFallback

            do {
                let undoResult = try FolderMover.undoNoteMove(result, in: vaultRoot)

                let undone = self.reindexAfterMove([result.toRelativePath: undoResult.restoredRelativePath], undo: links)

                let restored = self.allNotes.first(where: { $0.id == undoResult.restoredRelativePath })
                    ?? self.allNotes.first(where: { $0.id.caseInsensitiveCompare(undoResult.restoredRelativePath) == .orderedSame })

                if shouldRestoreSelection {
                    self.sidebarSection = previousSidebarSection
                    if let previousFolderPath {
                        let expectingArchived = previousFolderPath.hasPrefix("_archive/")
                        if let indexed = self.resolveIndexedFolderPath(previousFolderPath, expectingArchived: expectingArchived) {
                            self.selectedFolderPath = indexed
                            self.expandFolderAncestors(of: indexed)
                        }
                    } else {
                        self.selectedFolderPath = nil
                    }
                    if let restored {
                        self.openNote(restored)
                    }
                } else if let restored {
                    self.expandAncestors(of: restored)
                }

                let renamedTitle = URL(fileURLWithPath: undoResult.restoredRelativePath)
                    .deletingPathExtension()
                    .lastPathComponent
                let renamedSuffix = undoResult.wasRenamed ? " (saved as \"\(renamedTitle)\")" : ""
                self.showToast("Undid move for \"\(title)\"\(renamedSuffix)" + undone.suffix)
            } catch FolderMoveError.sourceNotRegularFile {
                self.reindexVault()
                self.showToast("Could not undo: \"\(title)\" was moved or deleted.")
            } catch {
                self.reindexVault()
                self.errorBanner = ErrorBanner(
                    summary: "Undo move failed for \"\(title)\"",
                    details: error.localizedDescription,
                    retryAction: { [weak self] in
                        guard let self,
                              self.vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else { return }
                        self.undoNoteMove(
                            result,
                            links: links,
                            title: title,
                            inVaultRoot: vaultRoot,
                            wasSelected: wasSelected,
                            wasArchived: wasArchived,
                            postArchiveSelectedID: postArchiveSelectedID,
                            previousSidebarSection: previousSidebarSection,
                            previousFolderPath: previousFolderPath
                        )
                    }
                )
            }
        }
    }

    // MARK: - First-Class Archive / Unarchive (with 1-click Undo)

    func toggleArchiveForSelectedNote() {
        guard let note = selectedNote else { return }
        if note.isArchived {
            unarchiveNote(note)
        } else {
            archiveNote(note)
        }
    }

    func archiveNote(_ note: NoteItem) {
        guard !note.isArchived else { return }
        changeArchiveState(note)
    }

    func unarchiveNote(_ note: NoteItem) {
        guard note.isArchived, note.relativePath.hasPrefix("_archive/") else { return }
        changeArchiveState(note)
    }

    private func changeArchiveState(
        _ note: NoteItem, undo: (NoteMoveResult, WikiLinkEdits)? = nil
    ) {
        let vaultRoot = vaultURL
        let restoring = note.isArchived
        let verb = restoring ? "restoring" : "archiving"
        withFlushedEdits(
            inVaultRoot: vaultRoot, operationName: "\(verb) \"\(note.title)\"",
            blockingFailedDraftsMatching: { $0 == note.id }
        ) { [weak self] in
            guard let self else { return }
            guard FolderMover.itemExists(at: vaultRoot.appendingPathComponent(note.id)) else {
                self.reindexVault()
                return
            }
            let wasSelected = self.selectedNoteID == note.id
            do {
                let destination: String
                var move: NoteMoveResult?
                if let undo {
                    destination = try FolderMover.undoNoteMove(undo.0, in: vaultRoot).restoredRelativePath
                    if restoring {
                        FolderMover.pruneEmptyArchiveDirectories(containingRelativePath: note.id, in: vaultRoot)
                    }
                } else {
                    let path = restoring ? String(note.id.dropFirst("_archive/".count)) : "_archive/\(note.id)"
                    let folder = (path as NSString).deletingLastPathComponent
                    guard let result = try FolderMover.moveNote(fromRelativePath: note.id, toFolder: folder, in: vaultRoot) else { return }
                    move = result
                    destination = result.toRelativePath
                }
                let links = self.reindexAfterMove([note.id: destination], followingSelection: restoring, undo: undo?.1)
                let moved = self.allNotes.first { $0.id == destination }
                if restoring, let moved {
                    self.openNote(moved)
                } else if wasSelected {
                    if let next = self.recentNotes.first { self.openNote(next) }
                    else { self.clearSelectedNote() }
                }
                if let move {
                    let action = restoring ? "Restored" : "Archived"
                    guard let moved else {
                        self.showToast("\(action) \"\(note.title)\" but couldn't reopen it" + links.suffix)
                        return
                    }
                    self.showToast("\(action) \"\(note.title)\"" + links.suffix, undoLabel: "Undo") { [weak self] in
                        guard let self, self.vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else { return }
                        self.changeArchiveState(moved, undo: (move, links))
                    }
                } else {
                    let action = restoring ? "archive" : "restore"
                    self.showToast("Undid \(action) for \"\(note.title)\"" + links.suffix)
                }
            } catch {
                self.errorBanner = ErrorBanner(
                    summary: "\(restoring ? "Restore" : "Archive") failed for \"\(note.title)\"",
                    details: error.localizedDescription,
                    retryAction: { [weak self] in
                        guard let self, self.vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else { return }
                        self.changeArchiveState(note, undo: undo)
                    }
                )
            }
        }
    }

    // MARK: - Delete Note (Move to Trash with 1-click Undo)

    func deleteSelectedNote() {
        guard let note = selectedNote else { return }
        deleteNote(note)
    }

    func deleteNote(_ note: NoteItem) {
        let vaultRoot = vaultURL
        // Snapshot the visible list order before each flush attempt (including retries)
        // because saving pending edits bumps `modifiedAt` and can re-sort date-ordered lists.
        var preFlushReplacementNoteID: String?

        withFlushedEdits(
            inVaultRoot: vaultRoot,
            operationName: "moving \"\(note.title)\" to Trash",
            blockingFailedDraftsMatching: { $0 == note.id },
            beforeFlush: { [weak self] in
                guard let self else { return }
                preFlushReplacementNoteID = (self.selectedNoteID == note.id)
                    ? self.adjacentReplacementNoteID(forDeleting: note)
                    : nil
            }
        ) { [weak self] in
            guard let self else { return }
            let wasSelected = (self.selectedNoteID == note.id)
            let replacementNoteID = wasSelected ? preFlushReplacementNoteID : nil
            let srcURL = vaultRoot.appendingPathComponent(note.relativePath)
            guard FolderMover.itemExists(at: srcURL) else {
                self.reindexVault(autoSelectFallback: false)
                if wasSelected,
                   let replacementNoteID,
                   let replacement = self.allNotes.first(where: { $0.id == replacementNoteID }) {
                    self.openNote(replacement, expandAncestors: false, syncThreePaneFolder: false)
                }
                return
            }

            do {
                let trashedURL = try self.trashItemHandler(srcURL)
                self.reindexVault(autoSelectFallback: false)
                if wasSelected,
                   let replacementNoteID,
                   let replacement = self.allNotes.first(where: { $0.id == replacementNoteID }) {
                    self.openNote(replacement, expandAncestors: false, syncThreePaneFolder: false)
                }
                if let trashedURL {
                    self.showToast("Moved \"\(note.title)\" to Trash", undoLabel: "Undo") { [weak self] in
                        self?.restoreDeletedNote(from: trashedURL, toOriginalRelativePath: note.relativePath, inVaultRoot: vaultRoot, title: note.title)
                    }
                } else {
                    self.showToast("Moved \"\(note.title)\" to Trash")
                }
            } catch {
                self.errorBanner = ErrorBanner(
                    summary: "Delete failed for \"\(note.title)\"",
                    details: "TRASH \(srcURL.path)\n\(error.localizedDescription)",
                    retryAction: { [weak self] in
                        guard let self,
                              self.vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else { return }
                        self.deleteNote(note)
                    }
                )
            }
        }
    }

    private func restoreDeletedNote(from trashedURL: URL, toOriginalRelativePath relativePath: String, inVaultRoot vaultRoot: URL, title: String) {
        guard vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else {
            showToast("Switch back to \(vaultRoot.lastPathComponent) to undo delete.")
            return
        }

        withFlushedEdits(inVaultRoot: vaultRoot, operationName: "restoring \"\(title)\" from Trash") { [weak self] in
            guard let self else { return }
            let dstURL = self.uniqueURL(for: vaultRoot.appendingPathComponent(relativePath))
            let restoredRel = dstURL.path.replacingOccurrences(of: vaultRoot.path + "/", with: "")
            do {
                try FileManager.default.createDirectory(
                    at: dstURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try FileManager.default.moveItem(at: trashedURL, to: dstURL)
                self.reindexVault()
                if let restored = self.allNotes.first(where: { $0.id == restoredRel }) {
                    self.openNote(restored)
                }
                self.showToast("Restored \"\(title)\" from Trash")
            } catch {
                self.errorBanner = ErrorBanner(
                    summary: "Restore from Trash failed for \"\(title)\"",
                    details: "MOVE \(trashedURL.path) -> \(dstURL.path)\n\(error.localizedDescription)",
                    retryAction: { [weak self] in
                        guard let self,
                              self.vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else { return }
                        self.restoreDeletedNote(
                            from: trashedURL,
                            toOriginalRelativePath: relativePath,
                            inVaultRoot: vaultRoot,
                            title: title
                        )
                    }
                )
            }
        }
    }

    // MARK: - Folder Creation, Archive, Restore & Move to Trash (with 1-click Undo)

    func promptNewFolder(inside parentFolderID: String) {
        newFolderParentPath = parentFolderID
    }

    func createFolder(named rawName: String, inside parentFolderID: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }

        if name == "." ||
           name == ".." ||
           name.hasPrefix(".") ||
           name.contains("/") ||
           name.contains("\\") ||
           name.contains("\0") ||
           FolderMover.isIgnoredTopLevel(name) {
            errorBanner = ErrorBanner(
                summary: "Invalid folder name \"\(name)\"",
                details: "Folder names must be a single non-hidden name without path separators.",
                retryAction: nil
            )
            return
        }

        if parentFolderID.split(separator: "/").contains(where: { $0.hasPrefix(".") }) {
            errorBanner = ErrorBanner(
                summary: "Could not create folder \"\(name)\"",
                details: "Creating subfolders inside hidden folder \"\(parentFolderID)\" is not supported.",
                retryAction: nil
            )
            return
        }

        let vaultRoot = vaultURL
        withFlushedEdits(
            inVaultRoot: vaultRoot,
            operationName: "creating folder \"\(name)\""
        ) { [weak self] in
            guard let self else { return }
            let parentURL: URL
            do {
                parentURL = try FolderMover.validateFolderPath(parentFolderID, in: vaultRoot, expectingArchived: false)
            } catch {
                self.errorBanner = ErrorBanner(
                    summary: "Could not create folder \"\(name)\"",
                    details: error.localizedDescription,
                    retryAction: nil
                )
                return
            }

            guard FolderMover.isRealDirectory(at: parentURL) else {
                self.reindexVault()
                self.errorBanner = ErrorBanner(
                    summary: "Could not create folder \"\(name)\"",
                    details: "Parent folder does not exist on disk: \(parentFolderID)",
                    retryAction: nil
                )
                return
            }

            do {
                let existingEntries = try FileManager.default.contentsOfDirectory(atPath: parentURL.path)
                if let conflict = existingEntries.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                    self.errorBanner = ErrorBanner(
                        summary: "Folder \"\(name)\" already exists",
                        details: "CREATE \(parentFolderID)/\(name)\nAn item named \"\(conflict)\" already exists in \(parentFolderID)/.",
                        retryAction: nil
                    )
                    return
                }

                let childURL = parentURL.appendingPathComponent(name, isDirectory: true)
                try FileManager.default.createDirectory(at: childURL, withIntermediateDirectories: false)
                if (try? childURL.resourceValues(forKeys: [.isPackageKey]).isPackage) == true {
                    try? FileManager.default.removeItem(at: childURL)
                    self.errorBanner = ErrorBanner(
                        summary: "Invalid folder name \"\(name)\"",
                        details: "macOS treats \"\(name)\" as a package bundle, so Slate cannot show it as a folder.",
                        retryAction: nil
                    )
                    return
                }

                let childRelativePath = "\(parentFolderID)/\(name)"
                self.reindexVault()

                let indexedChildPath = self.resolveIndexedFolderPath(childRelativePath, expectingArchived: false) ?? childRelativePath
                self.expandFolderAncestors(of: parentFolderID)
                if self.useThreePaneLayout {
                    self.sidebarSection = .notes
                    self.selectedFolderPath = indexedChildPath
                }
                self.showToast("Created folder \"\(name)\"")
            } catch {
                self.errorBanner = ErrorBanner(
                    summary: "Could not create folder \"\(name)\"",
                    details: "CREATE \(parentFolderID)/\(name)\n\(error.localizedDescription)",
                    retryAction: nil
                )
            }
        }
    }

    private static func folderContains(_ folderID: String, path: String) -> Bool {
        path == folderID || path.hasPrefix(folderID + "/")
    }

    private static func noteCountSuffix(_ count: Int) -> String {
        guard count > 0 else { return "" }
        return count == 1 ? " (1 note)" : " (\(count) notes)"
    }

    private func countNotes(inFolder folderID: String) -> Int {
        allNotes.reduce(0) { count, note in
            Self.folderContains(folderID, path: note.folderPath) ? count + 1 : count
        }
    }

    private func pruneFolderUIState(for folderID: String) {
        expandedFolders = expandedFolders.filter { !Self.folderContains(folderID, path: $0) }
        if let selected = selectedFolderPath, Self.folderContains(folderID, path: selected) {
            selectedFolderPath = nil
        }
    }

    private func mappedRelativePath(
        for originalURL: URL,
        via entries: [FolderMoveLedger.Entry],
        in vaultRoot: URL
    ) -> String? {
        let canonicalVault = vaultRoot.standardizedFileURL.resolvingSymlinksInPath()
        let vaultPrefix = canonicalVault.path.hasSuffix("/") ? canonicalVault.path : canonicalVault.path + "/"

        for entry in entries {
            let fromPath = entry.from.path
            let toPath = entry.to.path
            if originalURL.path == fromPath {
                if toPath.hasPrefix(vaultPrefix) {
                    return String(toPath.dropFirst(vaultPrefix.count))
                }
            } else if originalURL.path.hasPrefix(fromPath + "/") {
                let suffix = String(originalURL.path.dropFirst(fromPath.count + 1))
                let mappedPath = (toPath as NSString).appendingPathComponent(suffix)
                if mappedPath.hasPrefix(vaultPrefix) {
                    return String(mappedPath.dropFirst(vaultPrefix.count))
                }
            }
        }
        return nil
    }

    private func mappedRelativePath(
        for originalRelPath: String,
        via ledger: FolderMoveLedger,
        in vaultRoot: URL
    ) -> String? {
        let canonicalVault = vaultRoot.standardizedFileURL.resolvingSymlinksInPath()
        let originalURL = canonicalVault.appendingPathComponent(originalRelPath)
        return mappedRelativePath(for: originalURL, via: ledger.movedEntries, in: vaultRoot)
    }

    func archiveFolder(_ folderID: String) {
        moveFolderBetweenActiveAndArchive(folderID, archiving: true)
    }

    func unarchiveFolder(_ archivedFolderID: String) {
        moveFolderBetweenActiveAndArchive(archivedFolderID, archiving: false)
    }

    private func moveFolderBetweenActiveAndArchive(_ folderID: String, archiving: Bool) {
        let vaultRoot = vaultURL
        let folderName = (folderID as NSString).lastPathComponent
        let verbGerund = archiving ? "archiving" : "restoring"
        let verbTitle = archiving ? "Archive" : "Restore"
        let verbPast = archiving ? "Archived" : "Restored"
        let undoToastText = archiving ? "Restored \"\(folderName)\"" : "Re-archived \"\(folderName)\""

        withFlushedEdits(
            inVaultRoot: vaultRoot,
            operationName: "\(verbGerund) folder \"\(folderName)\"",
            blockingFailedDraftsMatching: { $0.hasPrefix(folderID + "/") }
        ) { [weak self] in
            guard let self else { return }
            let srcURL: URL
            let dstURL: URL
            let targetFolderID: String
            do {
                srcURL = try FolderMover.validateFolderPath(folderID, in: vaultRoot, expectingArchived: !archiving)
                targetFolderID = archiving
                    ? "_archive/\(folderID)"
                    : String(folderID.dropFirst("_archive/".count))
                dstURL = try FolderMover.validateFolderPath(targetFolderID, in: vaultRoot, expectingArchived: archiving)
            } catch {
                self.errorBanner = ErrorBanner(
                    summary: "\(verbTitle) failed for folder \"\(folderName)\"",
                    details: error.localizedDescription,
                    retryAction: nil
                )
                return
            }

            guard FolderMover.isRealDirectory(at: srcURL) else {
                self.reindexVault()
                return
            }

            let prevSelectedID = self.selectedNoteID
            let prevSelectedInside = prevSelectedID.map { $0.hasPrefix(folderID + "/") } ?? false
            let prevSelectedFolder = self.selectedFolderPath
            let wasSelectedFolder = prevSelectedFolder.map { Self.folderContains(folderID, path: $0) } ?? false

            do {
                let ledger = try FolderMover.mergeMove(from: srcURL, to: dstURL, inside: vaultRoot)
                if !archiving {
                    FolderMover.pruneEmptyArchiveDirectories(containingRelativePath: folderID, in: vaultRoot)
                }

                self.pruneFolderUIState(for: folderID)
                let preservedParentFolder = self.selectedFolderPath
                let root = vaultRoot.standardizedFileURL.resolvingSymlinksInPath()
                var paths = [String: String]()
                for entry in ledger.movedEntries {
                    let original = String(entry.from.path.dropFirst(root.path.count + 1))
                    paths[original] = FolderMover.movedRelativePath(of: entry.to, vaultRoot: root)
                }
                let links = self.reindexAfterMove(paths, followingSelection: !archiving)

                if archiving {
                    if let parent = preservedParentFolder,
                       self.folderExistsInIndex(parent, expectingArchived: false) {
                        self.selectedFolderPath = parent
                    }
                    if prevSelectedInside {
                        self.selectFallbackNote(inArchivedContext: false)
                    }
                } else {
                    let restoredNote: NoteItem? = {
                        guard prevSelectedInside,
                              let prevSelectedID,
                              let mappedID = self.mappedRelativePath(for: prevSelectedID, via: ledger, in: vaultRoot) else {
                            return nil
                        }
                        return self.allNotes.first(where: { $0.id == mappedID })
                            ?? self.allNotes.first(where: { $0.id.caseInsensitiveCompare(mappedID) == .orderedSame })
                    }()
                    let indexedTargetFolder = self.resolveIndexedFolderPath(targetFolderID, expectingArchived: false)

                    if prevSelectedInside || wasSelectedFolder {
                        self.sidebarSection = .notes
                    }
                    if let restoredNote {
                        self.openNote(restoredNote)
                    }
                    if wasSelectedFolder, let indexedTargetFolder {
                        self.selectedFolderPath = indexedTargetFolder
                        self.expandFolderAncestors(of: indexedTargetFolder)
                    } else if prevSelectedInside, self.useThreePaneLayout, let folder = indexedTargetFolder {
                        self.selectedFolderPath = folder
                        self.expandFolderAncestors(of: folder)
                    }
                }

                let renamedSuffix = ledger.renamedFileCount > 0
                    ? " · \(ledger.renamedFileCount) renamed to avoid conflicts"
                    : ""
                let suffix = Self.noteCountSuffix(links.moves.count) + renamedSuffix
                let noteToReopen = prevSelectedInside ? prevSelectedID : nil
                let folderToReselect = wasSelectedFolder ? prevSelectedFolder : nil
                self.showToast("\(verbPast) \"\(folderName)\"\(suffix)" + links.suffix, undoLabel: "Undo") { [weak self] in
                    self?.undoFolderMove(
                        ledger,
                        links: links,
                        inVaultRoot: vaultRoot,
                        toastText: undoToastText,
                        folderToReselect: folderToReselect,
                        reopenNoteID: noteToReopen
                    )
                }
            } catch {
                self.errorBanner = ErrorBanner(
                    summary: "\(verbTitle) failed for folder \"\(folderName)\"",
                    details: "MOVE \(srcURL.path) -> \(dstURL.path)\n\(error.localizedDescription)",
                    retryAction: { [weak self] in
                        guard let self,
                              self.vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else { return }
                        self.moveFolderBetweenActiveAndArchive(folderID, archiving: archiving)
                    }
                )
            }
        }
    }

    private static func findFolderID(_ target: String, in nodes: [FolderNode], caseInsensitive: Bool = false) -> String? {
        for node in nodes {
            let matches = caseInsensitive
                ? (node.id.caseInsensitiveCompare(target) == .orderedSame)
                : (node.id == target)
            if matches { return node.id }
            if let found = findFolderID(target, in: node.subfolders, caseInsensitive: caseInsensitive) {
                return found
            }
        }
        return nil
    }

    private func folderExistsInIndex(_ folderID: String, expectingArchived: Bool) -> Bool {
        let roots = expectingArchived ? archivedRootFolders : rootFolders
        return Self.findFolderID(folderID, in: roots) != nil
    }

    private func resolveIndexedFolderPath(_ folderID: String, expectingArchived: Bool) -> String? {
        let roots = expectingArchived ? archivedRootFolders : rootFolders
        return Self.findFolderID(folderID, in: roots)
            ?? Self.findFolderID(folderID, in: roots, caseInsensitive: true)
    }

    private func selectFallbackNote(inArchivedContext: Bool) {
        let paneCandidate: NoteItem? = (useThreePaneLayout && selectedFolderPath != nil)
            ? notesForMiddlePane.first
            : nil
        let fallback = paneCandidate ?? (inArchivedContext ? archivedNotes.first : recentNotes.first)
        if let next = fallback {
            openNote(next)
        } else {
            clearSelectedNote()
        }
    }

    private func restoreFolderAndNoteSelectionAfterUndo(
        folderToReselect: String?,
        reopenNoteID: String?
    ) {
        if let referencePath = folderToReselect ?? reopenNoteID {
            let isArchivedTarget = referencePath.hasPrefix("_archive/")
            sidebarSection = isArchivedTarget ? .archive : .notes
        }
        if let folderToReselect {
            let isArchivedTarget = folderToReselect.hasPrefix("_archive/")
            if let indexedFolder = resolveIndexedFolderPath(folderToReselect, expectingArchived: isArchivedTarget) {
                selectedFolderPath = indexedFolder
                expandFolderAncestors(of: indexedFolder)
            }
        }
        if let reopenNoteID,
           let note = allNotes.first(where: { $0.id == reopenNoteID })
            ?? allNotes.first(where: { $0.id.caseInsensitiveCompare(reopenNoteID) == .orderedSame }) {
            openNote(note)
        }
    }

    private func undoFolderMove(
        _ ledger: FolderMoveLedger,
        links: WikiLinkEdits,
        inVaultRoot vaultRoot: URL,
        toastText: String,
        folderToReselect: String?,
        reopenNoteID: String?
    ) {
        guard vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else {
            showToast("Switch back to \(vaultRoot.lastPathComponent) to undo.")
            return
        }

        withFlushedEdits(
            inVaultRoot: vaultRoot,
            operationName: "undoing folder move",
            blockingFailedDraftsMatching: { id in
                let canonicalVault = vaultRoot.standardizedFileURL.resolvingSymlinksInPath()
                let currentURL = canonicalVault.appendingPathComponent(id).standardizedFileURL
                let currentPath = (try? currentURL.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath) ?? currentURL.path
                return ledger.movedEntries.contains { entry in
                    let movedURL = entry.to.standardizedFileURL
                    let movedPath = (try? movedURL.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath) ?? movedURL.path
                    return currentPath == movedPath || currentPath.hasPrefix(movedPath + "/")
                }
            }
        ) { [weak self] in
            guard let self else { return }
            do {
                let result = try FolderMover.reverse(ledger, inside: vaultRoot)

                let root = vaultRoot.standardizedFileURL.resolvingSymlinksInPath()
                var reverse = [String: String]()
                for entry in result.movedEntries {
                    let moved = FolderMover.movedRelativePath(of: entry.from, vaultRoot: root)
                    reverse[moved] = FolderMover.movedRelativePath(of: entry.to, vaultRoot: root)
                }
                let undone = self.reindexAfterMove(reverse, undo: links)
                let resolvedNoteID: String? = reopenNoteID.map { id in
                    let canonicalVault = vaultRoot.standardizedFileURL.resolvingSymlinksInPath()
                    let originalURL = canonicalVault.appendingPathComponent(id)
                    return self.mappedRelativePath(for: originalURL, via: result.restoredEntries, in: vaultRoot) ?? id
                }
                self.restoreFolderAndNoteSelectionAfterUndo(
                    folderToReselect: folderToReselect,
                    reopenNoteID: resolvedNoteID
                )

                var details: [String] = []
                if result.skippedMissingCount > 0 {
                    details.append("\(result.skippedMissingCount) missing skipped")
                }
                if result.renamedConflictCount > 0 {
                    details.append("\(result.renamedConflictCount) renamed to avoid conflicts")
                }
                self.showToast((details.isEmpty ? toastText : "\(toastText) (\(details.joined(separator: ", ")))") + undone.suffix)
            } catch {
                self.reindexVault()
                self.errorBanner = ErrorBanner(
                    summary: "Undo failed for folder move",
                    details: error.localizedDescription,
                    retryAction: { [weak self] in
                        guard let self,
                              self.vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else { return }
                        self.undoFolderMove(
                            ledger,
                            links: links,
                            inVaultRoot: vaultRoot,
                            toastText: toastText,
                            folderToReselect: folderToReselect,
                            reopenNoteID: reopenNoteID
                        )
                    }
                )
            }
        }
    }

    func deleteFolder(_ folderID: String) {
        let vaultRoot = vaultURL
        let folderName = (folderID as NSString).lastPathComponent

        withFlushedEdits(
            inVaultRoot: vaultRoot,
            operationName: "moving folder \"\(folderName)\" to Trash",
            blockingFailedDraftsMatching: { $0.hasPrefix(folderID + "/") }
        ) { [weak self] in
            guard let self else { return }
            let srcURL: URL
            do {
                srcURL = try FolderMover.validateFolderPath(folderID, in: vaultRoot, expectingArchived: nil)
            } catch {
                self.errorBanner = ErrorBanner(
                    summary: "Delete failed for folder \"\(folderName)\"",
                    details: error.localizedDescription,
                    retryAction: nil
                )
                return
            }

            guard FolderMover.isRealDirectory(at: srcURL) else {
                self.reindexVault()
                return
            }

            let noteCount = self.countNotes(inFolder: folderID)
            let prevSelectedID = self.selectedNoteID
            let prevSelectedInside = prevSelectedID.map { $0.hasPrefix(folderID + "/") } ?? false
            let prevSelectedFolder = self.selectedFolderPath
            let wasSelectedFolder = prevSelectedFolder.map { Self.folderContains(folderID, path: $0) } ?? false
            let inArchivedContext = folderID.hasPrefix("_archive/") && self.sidebarSection == .archive

            do {
                let trashedURL = try self.trashItemHandler(srcURL)
                if folderID.hasPrefix("_archive/") {
                    FolderMover.pruneEmptyArchiveDirectories(containingRelativePath: folderID, in: vaultRoot)
                }

                self.pruneFolderUIState(for: folderID)
                let preservedParentFolder = self.selectedFolderPath
                self.reindexVault()

                if let parent = preservedParentFolder,
                   self.folderExistsInIndex(parent, expectingArchived: parent.hasPrefix("_archive/")) {
                    self.selectedFolderPath = parent
                }
                if prevSelectedInside {
                    self.selectFallbackNote(inArchivedContext: inArchivedContext)
                }

                let suffix = Self.noteCountSuffix(noteCount)
                let noteToReopen = prevSelectedInside ? prevSelectedID : nil
                let folderToReselect = wasSelectedFolder ? prevSelectedFolder : nil
                if let trashedURL {
                    self.showToast("Moved \"\(folderName)\" to Trash\(suffix)", undoLabel: "Undo") { [weak self] in
                        self?.restoreDeletedFolder(
                            from: trashedURL,
                            toOriginalRelativePath: folderID,
                            inVaultRoot: vaultRoot,
                            name: folderName,
                            folderToReselect: folderToReselect,
                            reopenNoteID: noteToReopen
                        )
                    }
                } else {
                    self.showToast("Moved \"\(folderName)\" to Trash\(suffix)")
                }
            } catch {
                self.errorBanner = ErrorBanner(
                    summary: "Delete failed for folder \"\(folderName)\"",
                    details: "TRASH \(srcURL.path)\n\(error.localizedDescription)",
                    retryAction: { [weak self] in
                        guard let self,
                              self.vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else { return }
                        self.deleteFolder(folderID)
                    }
                )
            }
        }
    }

    private func restoreDeletedFolder(
        from trashedURL: URL,
        toOriginalRelativePath folderID: String,
        inVaultRoot vaultRoot: URL,
        name: String,
        folderToReselect: String?,
        reopenNoteID: String?
    ) {
        guard vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else {
            showToast("Switch back to \(vaultRoot.lastPathComponent) to undo delete.")
            return
        }

        withFlushedEdits(inVaultRoot: vaultRoot, operationName: "restoring folder \"\(name)\" from Trash") { [weak self] in
            guard let self else { return }
            do {
                let dstURL = try FolderMover.validateFolderPath(folderID, in: vaultRoot, expectingArchived: nil)
                let ledger = try FolderMover.restoreDirectory(from: trashedURL, to: dstURL, inside: vaultRoot)

                self.reindexVault()
                let resolvedNoteID: String? = reopenNoteID.map { id in
                    let folderPrefix = folderID + "/"
                    guard id.hasPrefix(folderPrefix) else { return id }
                    let relativeInsideFolder = String(id.dropFirst(folderPrefix.count))
                    let trashedNoteURL = trashedURL.standardizedFileURL.appendingPathComponent(relativeInsideFolder)
                    return self.mappedRelativePath(for: trashedNoteURL, via: ledger.movedEntries, in: vaultRoot) ?? id
                }
                self.restoreFolderAndNoteSelectionAfterUndo(
                    folderToReselect: folderToReselect,
                    reopenNoteID: resolvedNoteID
                )
                let renamedSuffix = ledger.renamedFileCount > 0
                    ? " (\(ledger.renamedFileCount) renamed to avoid conflicts)"
                    : ""
                self.showToast("Restored \"\(name)\" from Trash\(renamedSuffix)")
            } catch {
                self.errorBanner = ErrorBanner(
                    summary: "Restore from Trash failed for folder \"\(name)\"",
                    details: "MOVE \(trashedURL.path) -> \(folderID)\n\(error.localizedDescription)",
                    retryAction: { [weak self] in
                        guard let self,
                              self.vaultURL.standardizedFileURL == vaultRoot.standardizedFileURL else { return }
                        self.restoreDeletedFolder(
                            from: trashedURL,
                            toOriginalRelativePath: folderID,
                            inVaultRoot: vaultRoot,
                            name: name,
                            folderToReselect: folderToReselect,
                            reopenNoteID: reopenNoteID
                        )
                    }
                )
            }
        }
    }

    private func uniqueURL(for url: URL) -> URL {
        FolderMover.uniqueURL(for: url, isDirectory: false)
    }

    // MARK: - Vault Switching

    func openVaultFolderPanel() {
        guard !isSwitchingVault else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose a Markdown vault folder to open"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        switchVault(to: url)
    }

    func switchVault(to url: URL) {
        guard !isSwitchingVault else { return }
        isSwitchingVault = true
        let generation = editorLoadGeneration
        editorController.setReadOnly(true)
        let flush = flushEditorHandler ?? editorController.flushSave
        flush { [weak self] flushed in
            guard let self else { return }
            defer {
                self.isSwitchingVault = false
                if self.editorLoadGeneration == generation {
                    self.editorController.setReadOnly(false)
                }
            }
            guard flushed else {
                self.showToast("Could not flush unsaved edits before switching vaults.")
                return
            }
            guard self.flushDraftsBeforeLeaving() else { return }
            self.defaults.set(url.path, forKey: "notesapp.vaultPath")
            self.vaultURL = url
            self.selectedFolderPath = nil
            self.noteListFilterText = ""
            self.startWatchingVault()
            self.reloadVault()
            self.showToast("Opened \(url.lastPathComponent)")
        }
    }

    // MARK: - Instant Search (Excludes _archive/ by default)

    func search(query rawQuery: String, includeArchived: Bool) -> [SearchResult] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let pool = includeArchived ? allNotes : allNotes.filter { !$0.isArchived }

        if query.isEmpty {
            return pool
                .sorted { $0.modifiedAt > $1.modifiedAt }
                .prefix(25)
                .map { note in
                    SearchResult(
                        id: note.id,
                        note: note,
                        score: 0,
                        snippet: note.searchPreview,
                        matchedLineNumber: nil,
                        matchKind: .title
                    )
                }
        }

        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        var results: [(note: NoteItem, score: Int, kind: SearchResult.MatchKind, bodyTerm: String?)] = []
        results.reserveCapacity(40)

        noteLoop: for note in pool {
            let title = note.displayTitle.lowercased()
            let path = note.relativePath.lowercased()
            let content = note.visibleContent.lowercased()
            func matchesTitleOrPath(_ term: String) -> Bool {
                title.contains(term) || path.contains(term)
            }

            var score = 0
            var kind: SearchResult.MatchKind = .content

            if title == query {
                score = 1000
                kind = .title
            } else if title.hasPrefix(query) {
                score = 750
                kind = .title
            } else if title.contains(query) {
                score = 550
                kind = .title
            } else if path.contains(query) {
                score = 350
                kind = .path
            } else if terms.count > 1 && terms.allSatisfy(matchesTitleOrPath) {
                score = 320
                kind = .path
            }

            var bodyTerm: String?
            if content.contains(query) {
                bodyTerm = query
                score += (score == 0 ? 150 : 60)
            } else if score > 0 && terms.count > 1 {
                bodyTerm = terms.first
            } else if terms.count > 1 {
                // Show the first term needed from the body, not a repeated title.
                for term in terms where !matchesTitleOrPath(term) {
                    guard content.contains(term) else { continue noteLoop }
                    if bodyTerm == nil { bodyTerm = term }
                }
                score = 110
            }

            guard score > 0 else { continue }

            // Slight penalty for archived notes when included, so active notes rank first
            if note.isArchived { score -= 40 }

            results.append((note, score, kind, bodyTerm))
        }

        results.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.note.modifiedAt > rhs.note.modifiedAt
        }
        return results.prefix(40).map { result in
            let note = result.note
            let content = note.visibleContent
            let match = result.bodyTerm.flatMap { content.range(of: $0, options: .caseInsensitive) }
            let snippet = match.map { extractSnippet(from: content, around: $0) }
            return SearchResult(
                id: note.id,
                note: note,
                score: result.score,
                snippet: snippet?.text ?? note.searchPreview,
                matchedLineNumber: snippet?.lineNumber,
                matchKind: result.kind
            )
        }
    }

    private func extractSnippet(from content: String, around range: Range<String.Index>) -> (text: String, lineNumber: Int) {
        // Compute line number and extract the matching line + brief context
        let prefix = content[..<range.lowerBound]
        let lineNumber = prefix.reduce(into: 1) { count, ch in if ch.isNewline { count += 1 } }

        let lineStart = prefix.lastIndex(where: \.isNewline).map { content.index(after: $0) } ?? content.startIndex
        let lineEnd = content[range.lowerBound...].firstIndex(where: \.isNewline) ?? content.endIndex
        let line = content[lineStart..<lineEnd]

        if line.count <= 150 {
            return (line.trimmingCharacters(in: .whitespaces), lineNumber)
        }
        let startIdx = line.index(range.lowerBound, offsetBy: -50, limitedBy: lineStart) ?? lineStart
        let endIdx = line.index(startIdx, offsetBy: 140, limitedBy: lineEnd) ?? lineEnd
        let prefixDots = startIdx > lineStart ? "…" : ""
        let suffixDots = endIdx < line.endIndex ? "…" : ""
        return ("\(prefixDots)\(line[startIdx..<endIdx])\(suffixDots)", lineNumber)
    }

    // MARK: - Git Status, History & Sync

    func refreshGitStatus() {
        let url = vaultURL
        Task {
            let status = await gitService.status(in: url)
            self.gitStatus = status
        }
    }

    func refreshSelectedNoteHistory() {
        historyTask?.cancel()
        guard let note = selectedNote else {
            noteHistory = []
            return
        }
        isLoadingHistory = true
        let url = vaultURL
        let relPath = note.relativePath

        historyTask = Task {
            let commits = await gitService.history(for: relPath, in: url)
            guard !Task.isCancelled else { return }
            self.noteHistory = commits
            self.isLoadingHistory = false
        }
    }

    func triggerSync() {
        guard !isSyncing, flushAllDrafts() else { return }
        isSyncing = true
        errorBanner = nil

        let url = vaultURL

        Task { [weak self] in
            guard let self else { return }
            do {
                let message = try await gitService.sync(in: url)
                self.isSyncing = false
                self.reloadVault()
                self.showToast(message)
            } catch {
                self.isSyncing = false
                self.errorBanner = ErrorBanner(
                    summary: "Git sync failed",
                    details: error.localizedDescription,
                    retryAction: { [weak self] in self?.triggerSync() }
                )
            }
        }
    }

    // MARK: - Quiet Feedback

    func showToast(_ text: String, undoLabel: String? = nil, undoAction: (@MainActor () -> Void)? = nil) {
        toastDismissTask?.cancel()
        toast = ToastMessage(text: text, undoLabel: undoLabel, undoAction: undoAction)
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(undoAction != nil ? 6 : 3))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }
}
