import AppKit
import XCTest
@testable import NotesApp

@MainActor
final class NotesAppLifecycleTests: XCTestCase {
    private var tempRoot: URL!
    private var vaultRoot: URL!
    private var defaultsSuiteName: String!
    private var testDefaults: UserDefaults!

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("slate-lifecycle-tests-\(UUID().uuidString)")
        vaultRoot = tempRoot.appendingPathComponent("vault")
        try FileManager.default.createDirectory(at: vaultRoot, withIntermediateDirectories: true)

        defaultsSuiteName = "app.slate.lifecycle.tests.\(UUID().uuidString)"
        testDefaults = UserDefaults(suiteName: defaultsSuiteName)!
    }

    override func tearDown() async throws {
        if let suite = defaultsSuiteName {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 480, height: 320),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    private func makeStore(noteContent: String = "# Initial\n") throws -> (VaultStore, URL) {
        let noteURL = vaultRoot.appendingPathComponent("inbox/sample.md")
        try FileManager.default.createDirectory(
            at: noteURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try noteContent.write(to: noteURL, atomically: true, encoding: .utf8)
        let store = VaultStore(
            initialVaultURL: vaultRoot,
            defaults: testDefaults,
            startWatching: false,
            flushEditor: { $0(true) }
        )
        return (store, noteURL)
    }

    private final class TrackingWindow: NSWindow {
        var simulatedMiniaturized = false
        var deminiaturizeCallCount = 0

        override var isMiniaturized: Bool { simulatedMiniaturized }

        override func deminiaturize(_ sender: Any?) {
            deminiaturizeCallCount += 1
            simulatedMiniaturized = false
        }
    }

    private func makeTrackingWindow() -> TrackingWindow {
        let window = TrackingWindow(
            contentRect: NSRect(x: 100, y: 100, width: 480, height: 320),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    func testReopenOpensMainWindowAfterCloseEvenWhenOtherWindowsAreVisible() {
        let delegate = NotesAppDelegate()
        XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))

        let window = makeWindow()
        window.orderFront(nil)
        delegate.mainWindow = window

        var reopenCount = 0
        delegate.openMainWindow = {
            reopenCount += 1
            window.orderFront(nil)
        }

        // Visible main window: let AppKit handle normal activation without forcing reorder.
        XCTAssertTrue(delegate.isMainWindowVisible)
        XCTAssertTrue(delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: true))
        XCTAssertEqual(reopenCount, 0)

        // Close the main window (red X): Dock click must reopen it when no windows are visible...
        window.close()
        XCTAssertFalse(delegate.isMainWindowVisible)
        XCTAssertFalse(delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: false))
        XCTAssertEqual(reopenCount, 1)
        XCTAssertTrue(delegate.isMainWindowVisible)

        // ...and also when another window (such as Settings) reports hasVisibleWindows == true.
        window.close()
        XCTAssertFalse(delegate.isMainWindowVisible)
        XCTAssertFalse(delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: true))
        XCTAssertEqual(reopenCount, 2)
        XCTAssertTrue(delegate.isMainWindowVisible)

        window.close()
    }

    func testReopenDeminiaturizesMainWindowDirectly() {
        let delegate = NotesAppDelegate()
        let window = makeTrackingWindow()
        window.orderFront(nil)
        delegate.mainWindow = window

        var openerCount = 0
        delegate.openMainWindow = { openerCount += 1 }

        window.simulatedMiniaturized = true
        XCTAssertFalse(delegate.isMainWindowVisible)
        XCTAssertFalse(delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: true))
        XCTAssertEqual(window.deminiaturizeCallCount, 1)
        XCTAssertEqual(openerCount, 0)
        XCTAssertTrue(delegate.isMainWindowVisible)

        window.close()
    }

    func testReopenFallsBackToDefaultWhenOpenerNotRegistered() {
        let delegate = NotesAppDelegate()
        XCTAssertTrue(delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: false))
    }

    func testMenuCommandsReopenClosedOrMinimizedWindowAndShowQuickSwitcher() throws {
        let (store, _) = try makeStore()
        let delegate = NotesAppDelegate()
        let window = makeTrackingWindow()
        window.orderFront(nil)
        delegate.mainWindow = window

        var fallbackOpens = 0
        let fallbackOpener = {
            fallbackOpens += 1
            window.orderFront(nil)
        }

        // Visible window: Quick Switcher toggles normally without reopening.
        XCTAssertFalse(store.showQuickSwitcher)
        delegate.toggleOrOpenQuickSwitcher(in: store, fallbackOpener: fallbackOpener)
        XCTAssertTrue(store.showQuickSwitcher)
        XCTAssertEqual(fallbackOpens, 0)
        delegate.toggleOrOpenQuickSwitcher(in: store, fallbackOpener: fallbackOpener)
        XCTAssertFalse(store.showQuickSwitcher)
        XCTAssertEqual(fallbackOpens, 0)

        // Closed window with Quick Switcher already armed: reopens and keeps it shown (never toggles off).
        store.showQuickSwitcher = true
        window.close()
        delegate.toggleOrOpenQuickSwitcher(in: store, fallbackOpener: fallbackOpener)
        XCTAssertEqual(fallbackOpens, 1)
        XCTAssertTrue(delegate.isMainWindowVisible)
        XCTAssertTrue(store.showQuickSwitcher)

        // Minimized window: deminiaturizes and shows Quick Switcher.
        store.showQuickSwitcher = false
        window.simulatedMiniaturized = true
        delegate.toggleOrOpenQuickSwitcher(in: store, fallbackOpener: fallbackOpener)
        XCTAssertEqual(window.deminiaturizeCallCount, 1)
        XCTAssertTrue(delegate.isMainWindowVisible)
        XCTAssertTrue(store.showQuickSwitcher)

        // File creation command while closed: reopens via fallback opener and runs action.
        window.close()
        let initialCount = store.allNotes.count
        delegate.presentMainWindowAndRun(fallbackOpener: fallbackOpener) {
            store.createNote(title: "Reopened Note", folder: "inbox")
        }
        XCTAssertEqual(fallbackOpens, 2)
        XCTAssertTrue(delegate.isMainWindowVisible)
        XCTAssertEqual(store.allNotes.count, initialCount + 1)

        window.close()
    }
}
