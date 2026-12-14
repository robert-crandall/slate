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

    func testAppStaysRunningAfterLastWindowClosed() {
        let delegate = NotesAppDelegate()
        XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
    }

    func testReopenOpensMainWindowAfterCloseEvenWhenOtherWindowsAreVisible() {
        let delegate = NotesAppDelegate()
        let window = makeWindow()
        window.orderFront(nil)
        delegate.attachMainWindow(window)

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

    func testReopenOpensMainWindowWhenMiniaturized() {
        final class MiniaturizedWindow: NSWindow {
            var simulatedMiniaturized = false
            override var isMiniaturized: Bool { simulatedMiniaturized }
        }

        let delegate = NotesAppDelegate()
        let window = MiniaturizedWindow(
            contentRect: NSRect(x: 100, y: 100, width: 480, height: 320),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        delegate.attachMainWindow(window)

        var reopenCount = 0
        delegate.openMainWindow = {
            reopenCount += 1
            window.simulatedMiniaturized = false
        }

        window.simulatedMiniaturized = true
        XCTAssertFalse(delegate.isMainWindowVisible)
        XCTAssertFalse(delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: true))
        XCTAssertEqual(reopenCount, 1)
        XCTAssertTrue(delegate.isMainWindowVisible)

        window.close()
    }

    func testReopenFallsBackToDefaultWhenOpenerNotRegistered() {
        let delegate = NotesAppDelegate()
        XCTAssertTrue(delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: false))
    }

    func testClosingMainWindowFlushesPendingDebouncedEdits() throws {
        let (store, noteURL) = try makeStore(noteContent: "# Initial\n")
        let note = try XCTUnwrap(store.allNotes.first(where: { $0.relativePath == "inbox/sample.md" }))
        store.selectNote(note)

        let delegate = NotesAppDelegate()
        delegate.store = store

        let mainWindow = makeWindow()
        let settingsWindow = makeWindow()
        mainWindow.orderFront(nil)
        settingsWindow.orderFront(nil)
        delegate.attachMainWindow(mainWindow)

        // Queue a debounced source edit that has not yet been written to disk.
        store.updateEditorText("# Saved on close\n")
        XCTAssertEqual(try String(contentsOf: noteURL, encoding: .utf8), "# Initial\n")

        // Closing an unrelated window must not flush as if it were the main window.
        settingsWindow.close()
        XCTAssertEqual(try String(contentsOf: noteURL, encoding: .utf8), "# Initial\n")

        // Closing the main window flushes the pending edit immediately.
        mainWindow.close()
        XCTAssertEqual(try String(contentsOf: noteURL, encoding: .utf8), "# Saved on close\n")
    }
}
