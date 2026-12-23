import SwiftUI
import AppKit

@MainActor
final class NotesAppDelegate: NSObject, NSApplicationDelegate {
    weak var store: VaultStore?
    weak var mainWindow: NSWindow?
    var openMainWindow: (() -> Void)?

    var isMainWindowVisible: Bool {
        guard let mainWindow else { return false }
        return mainWindow.isVisible && !mainWindow.isMiniaturized
    }

    func registerMainWindowOpenerIfNeeded(_ opener: @escaping () -> Void) {
        if openMainWindow == nil {
            openMainWindow = opener
        }
    }

    @discardableResult
    func reopenMainWindow(
        activating app: NSApplication = .shared,
        fallbackOpener: (() -> Void)? = nil
    ) -> Bool {
        if let mainWindow, mainWindow.isMiniaturized {
            mainWindow.deminiaturize(nil)
            mainWindow.makeKeyAndOrderFront(nil)
            app.activate()
            return true
        }
        guard let opener = openMainWindow ?? fallbackOpener else {
            return false
        }
        opener()
        app.activate()
        return true
    }

    func presentMainWindowAndRun(
        activating app: NSApplication = .shared,
        fallbackOpener: (() -> Void)? = nil,
        action: () -> Void
    ) {
        if !isMainWindowVisible {
            _ = reopenMainWindow(activating: app, fallbackOpener: fallbackOpener)
        }
        action()
    }

    func toggleOrOpenQuickSwitcher(
        in store: VaultStore,
        activating app: NSApplication = .shared,
        fallbackOpener: (() -> Void)? = nil
    ) {
        if isMainWindowVisible {
            store.showQuickSwitcher.toggle()
        } else {
            _ = reopenMainWindow(activating: app, fallbackOpener: fallbackOpener)
            store.showQuickSwitcher = true
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !isMainWindowVisible else { return true }
        return !reopenMainWindow(activating: sender)
    }

    var confirmQuitDespiteSaveFailure: (String) -> Bool = { message in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Could not save latest changes"
        alert.informativeText = message
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit Anyway")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let store else { return .terminateNow }
        guard store.editorController.canFlush else {
            if store.flushDraftsBeforeLeaving() {
                return .terminateNow
            }
            return confirmQuitDespiteSaveFailure(
                "Your latest edits could not be written to disk. Quit anyway and discard unsaved changes?"
            ) ? .terminateNow : .terminateCancel
        }
        var didReply = false
        store.editorController.flushSave { [weak self] flushed in
            guard !didReply else { return }
            didReply = true
            let saved = store.flushDraftsBeforeLeaving()
            if flushed && saved {
                sender.reply(toApplicationShouldTerminate: true)
            } else {
                let allowQuit = self?.confirmQuitDespiteSaveFailure(
                    "Your latest edits could not be saved before quitting. Quit anyway?"
                ) ?? false
                sender.reply(toApplicationShouldTerminate: allowQuit)
            }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !didReply else { return }
            didReply = true
            _ = store.flushDraftsBeforeLeaving()
            let allowQuit = self?.confirmQuitDespiteSaveFailure(
                "The editor did not finish flushing pending edits in time. Quit anyway?"
            ) ?? false
            sender.reply(toApplicationShouldTerminate: allowQuit)
        }
        return .terminateLater
    }
}

@main
struct NotesAppMain: App {
    static let mainWindowID = "main"

    @NSApplicationDelegateAdaptor(NotesAppDelegate.self) private var appDelegate
    @State private var store: VaultStore
    @State private var noteWindowOpen = false

    init() {
        let initialVaultURL = Self.parseCommandLineArgs()
        let vaultStore = VaultStore(initialVaultURL: initialVaultURL)
        _store = State(initialValue: vaultStore)
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        Window("Slate", id: Self.mainWindowID) {
            MainWindowRootView(store: store, appDelegate: appDelegate)
                .onAppear { noteWindowOpen = true }
                .onDisappear { noteWindowOpen = false }
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1280, height: 840)
        .commands {
            SlateFileCommands(store: store, appDelegate: appDelegate, noteWindowOpen: noteWindowOpen)

            CommandMenu("Note") {
                Button("Find in Note…") {
                    store.editorController.openFind()
                }
                .keyboardShortcut("f", modifiers: .command)

                Button("Find and Replace…") {
                    store.editorController.openFind(withReplace: true)
                }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .disabled(store.editorSurfaceMode != .wysiwyg || store.selectedNote == nil ||
                          store.isSwitchingVault || !store.editorController.isReady || store.editorController.isReadOnly)

                Button("Rename Note…") {
                    store.promptRenameSelectedNote()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(store.selectedNote == nil)

                Button("Duplicate Note") {
                    store.duplicateSelectedNote()
                }
                .disabled(store.selectedNote == nil)

                Button("Reveal in Finder") {
                    store.revealSelectedNote()
                }
                .disabled(store.selectedNote == nil)

                Button("Copy Relative Path") {
                    store.copySelectedNoteRelativePath()
                }
                .disabled(store.selectedNote == nil)

                Divider()

                Button(store.selectedNote?.isArchived == true ? "Restore from Archive" : "Archive Note") {
                    store.toggleArchiveForSelectedNote()
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])

                Button("Move to Trash", role: .destructive) {
                    store.deleteSelectedNote()
                }
                .keyboardShortcut(.delete, modifiers: [.command, .shift])
                .disabled(store.selectedNote == nil)

                Divider()

                let selectedFolder = store.isThreePaneVisible ? store.selectedFolderPath : nil
                let isArchivedFolder = selectedFolder?.hasPrefix("_archive/") == true
                let isDotFolder = selectedFolder.map { FolderMover.hasDotComponent($0) } ?? false

                Button("Rename Folder…") {
                    guard let folder = selectedFolder else { return }
                    store.promptRenameFolder(folder)
                }
                .disabled(selectedFolder == nil || isDotFolder)

                Button("Duplicate Folder") {
                    guard let folder = selectedFolder else { return }
                    store.duplicateFolder(folder)
                }
                .disabled(selectedFolder == nil || isDotFolder)

                Button("Reveal Folder in Finder") {
                    guard let folder = selectedFolder else { return }
                    store.revealFolder(folder)
                }
                .disabled(selectedFolder == nil)

                Button(isArchivedFolder ? "Restore Folder" : "Archive Folder") {
                    guard let folder = selectedFolder else { return }
                    if isArchivedFolder {
                        store.unarchiveFolder(folder)
                    } else {
                        store.archiveFolder(folder)
                    }
                }
                .disabled(selectedFolder == nil)

                Divider()

                Button("Move Folder to Trash", role: .destructive) {
                    guard let folder = selectedFolder else { return }
                    store.deleteFolder(folder)
                }
                .disabled(selectedFolder == nil)

                Divider()

                Button("Toggle WYSIWYG / Raw Markdown") {
                    store.toggleEditorSurfaceMode()
                }
                .keyboardShortcut("m", modifiers: [.command, .option])

                Divider()

                Button("Toggle Sidebar") {
                    store.showSidebar.toggle()
                }
                .keyboardShortcut("0", modifiers: .command)

                Button(store.isThreePaneVisible ? "Switch to 2-Pane View" : "Switch to 3-Pane View") {
                    store.toggleThreePaneLayout()
                }
                .keyboardShortcut("3", modifiers: [.command, .control])

                Button("Toggle Inspector") {
                    store.showInspector.toggle()
                    if store.showInspector && store.inspectorTab == .history {
                        store.refreshSelectedNoteHistory()
                    }
                }
                .keyboardShortcut("0", modifiers: [.command, .option])

                Button("Show Git History") {
                    store.inspectorTab = .history
                    store.showInspector = true
                    store.refreshSelectedNoteHistory()
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])

                Divider()

                Button("Bigger Text") {
                    store.editorZoom = min(1.5, store.editorZoom + 0.1)
                }
                .keyboardShortcut("+", modifiers: .command)

                Button("Smaller Text") {
                    store.editorZoom = max(0.8, store.editorZoom - 0.1)
                }
                .keyboardShortcut("-", modifiers: .command)

                Button("Reset Text Size") {
                    store.editorZoom = 1.0
                }
                .keyboardShortcut("0", modifiers: [.command, .control])
            }

            CommandMenu("Format") {
                Button("Bold") { store.editorController.runFormatCommand("bold") }
                    .keyboardShortcut("b", modifiers: .command)
                Button("Italic") { store.editorController.runFormatCommand("italic") }
                    .keyboardShortcut("i", modifiers: .command)
                Button("Inline Code") { store.editorController.runFormatCommand("code") }
                    .keyboardShortcut("e", modifiers: .command)
                Button("Link…") { store.editorController.runFormatCommand("link") }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
                Divider()
                Button("Heading 1") { store.editorController.runFormatCommand("h1") }
                    .keyboardShortcut("1", modifiers: [.command, .option])
                Button("Heading 2") { store.editorController.runFormatCommand("h2") }
                    .keyboardShortcut("2", modifiers: [.command, .option])
                Button("Heading 3") { store.editorController.runFormatCommand("h3") }
                    .keyboardShortcut("3", modifiers: [.command, .option])
                Divider()
                Button("Bullet List") { store.editorController.runFormatCommand("bulletList") }
                Button("Numbered List") { store.editorController.runFormatCommand("orderedList") }
                Button("Checklist") { store.editorController.runFormatCommand("taskList") }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                Button("Blockquote") { store.editorController.runFormatCommand("blockquote") }
                Button("Code Block") { store.editorController.runFormatCommand("codeBlock") }
                Button("Insert Table") { store.editorController.runFormatCommand("table") }
                Menu("Table") {
                    if let selection = store.activeTable {
                        TableMenuItems(store: store, selection: selection)
                    }
                }
                .disabled(store.activeTable == nil)
                Button("Note Alert") { store.editorController.runFormatCommand("callout-note") }
                Button("Divider") { store.editorController.runFormatCommand("hr") }
            }
        }

        Settings {
            SettingsView(store: store)
        }
    }

    private static func parseCommandLineArgs() -> URL {
        let args = CommandLine.arguments
        if let removedFlag = args.first(where: { $0 == "--read-only" || $0 == "--sandbox" }) {
            FileHandle.standardError.write(
                Data("NotesApp: \(removedFlag) is no longer supported; pass --vault <path> to open a specific folder.\n".utf8)
            )
            exit(EXIT_FAILURE)
        }
        if let vaultIdx = args.firstIndex(of: "--vault"), args.indices.contains(vaultIdx + 1) {
            return URL(fileURLWithPath: args[vaultIdx + 1])
        }
        return VaultStore.defaultLiveVaultURL
    }
}

private struct MainWindowRootView: View {
    let store: VaultStore
    let appDelegate: NotesAppDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ContentView(store: store)
            .frame(minWidth: store.isThreePaneVisible ? 1108 : 960, minHeight: 640)
            .background(
                MainWindowAccessor { window in
                    appDelegate.mainWindow = window
                }
            )
            .onAppear {
                appDelegate.store = store
                appDelegate.openMainWindow = {
                    openWindow(id: NotesAppMain.mainWindowID)
                }
            }
    }
}

private struct MainWindowAccessor: NSViewRepresentable {
    let onWindowAttach: (NSWindow) -> Void

    func makeNSView(context: Context) -> WindowObserverView {
        let view = WindowObserverView()
        view.onWindowAttach = onWindowAttach
        return view
    }

    func updateNSView(_ nsView: WindowObserverView, context: Context) {
        nsView.onWindowAttach = onWindowAttach
    }

    final class WindowObserverView: NSView {
        var onWindowAttach: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            onWindowAttach?(window)
        }
    }
}

private struct SlateFileCommands: Commands {
    let store: VaultStore
    let appDelegate: NotesAppDelegate
    let noteWindowOpen: Bool
    @Environment(\.openWindow) private var openWindow

    private var openMain: () -> Void {
        let open = openWindow
        return { open(id: NotesAppMain.mainWindowID) }
    }

    var body: some Commands {
        // Ensure Dock reopen works even if macOS launches Slate with the main window closed.
        let opener = openMain
        let delegate = appDelegate
        let _ = Task { @MainActor in
            delegate.registerMainWindowOpenerIfNeeded(opener)
        }

        CommandGroup(replacing: .newItem) {
            Button("New Note in Inbox") {
                appDelegate.presentMainWindowAndRun(fallbackOpener: opener) {
                    store.createNote(title: "Untitled Note", folder: "inbox")
                }
            }
            .keyboardShortcut("n", modifiers: .command)

            Button("Quick Switcher / Open Quickly…") {
                appDelegate.toggleOrOpenQuickSwitcher(in: store, fallbackOpener: opener)
            }
            .keyboardShortcut("k", modifiers: .command)

            Button("Open Vault Folder…") {
                appDelegate.presentMainWindowAndRun(fallbackOpener: opener) {
                    store.openVaultFolderPanel()
                }
            }
            .keyboardShortcut("o", modifiers: .command)

            Button("Open Quickly") {
                appDelegate.toggleOrOpenQuickSwitcher(in: store, fallbackOpener: opener)
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])

            Divider()

            Button("Reload Vault") {
                store.reloadVault()
            }
            .keyboardShortcut("r", modifiers: .command)

            Button("Sync Vault") {
                store.triggerSync()
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
        }

        CommandGroup(replacing: .printItem) {
            Button("Print…") {
                guard let window = appDelegate.mainWindow, window.isVisible else { return }
                store.printNote(in: window)
            }
            .keyboardShortcut("p", modifiers: .command)
            .disabled(!noteWindowOpen || !store.canPrintNote)
        }
    }
}
