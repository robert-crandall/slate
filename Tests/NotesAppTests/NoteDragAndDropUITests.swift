import AppKit
import SwiftUI
import XCTest
@testable import NotesApp

@MainActor
final class NoteDragAndDropUITests: XCTestCase {
    private var tempRoot: URL!
    private var vaultRoot: URL!
    private var trashRoot: URL!
    private var defaultsSuiteName: String!
    private var testDefaults: UserDefaults!

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("slate-dnd-ui-tests-\(UUID().uuidString)")
        vaultRoot = tempRoot.appendingPathComponent("vault")
        trashRoot = tempRoot.appendingPathComponent("trash")
        try FileManager.default.createDirectory(at: vaultRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)

        defaultsSuiteName = "app.slate.dnd.ui.tests.\(UUID().uuidString)"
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

    private func writeNote(_ relPath: String, content: String = "# Note\n") throws {
        let url = vaultRoot.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    private func makeStore() -> VaultStore {
        let trashDir = trashRoot!
        return VaultStore(
            initialVaultURL: vaultRoot,
            defaults: testDefaults,
            startWatching: false,
            flushEditor: { $0(true) },
            trashItem: { url in
                let dest = FolderMover.uniqueURL(
                    for: trashDir.appendingPathComponent(url.lastPathComponent),
                    isDirectory: FolderMover.isRealDirectory(at: url)
                )
                try FileManager.default.moveItem(at: url, to: dest)
                return dest
            }
        )
    }

    private func hostInWindow<V: View>(_ view: V, size: NSSize) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: 120, y: 120), size: size),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        window.orderFront(nil)
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.12))
        return window
    }

    private func simulateClick(in window: NSWindow, at point: NSPoint) {
        let ts = ProcessInfo.processInfo.systemUptime
        let down = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: point,
            modifierFlags: [],
            timestamp: ts,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1.0
        )!
        let up = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: point,
            modifierFlags: [],
            timestamp: ts + 0.02,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0.0
        )!
        window.sendEvent(down)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        window.sendEvent(up)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
    }

    private func waitUntil(timeout: TimeInterval = 2.0, condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        }
        return condition()
    }

    private func simulateDragAndDrop(
        in window: NSWindow,
        from start: NSPoint,
        to destination: NSPoint,
        until condition: () -> Bool
    ) -> Bool {
        let winNum = window.windowNumber
        let dragKick = NSPoint(x: start.x + 14, y: start.y)

        // CoreDrag runs a modal tracking loop once the drag begins, so schedule the
        // destination hover and release via `.common`-mode timers (which fire inside
        // `.eventTracking`) on the main run loop.
        let moveTimer = Timer(timeInterval: 0.12, repeats: false) { _ in
            MainActor.assumeIsolated {
                let ts = ProcessInfo.processInfo.systemUptime
                if let move = NSEvent.mouseEvent(
                    with: .leftMouseDragged,
                    location: destination,
                    modifierFlags: [],
                    timestamp: ts,
                    windowNumber: winNum,
                    context: nil,
                    eventNumber: 10,
                    clickCount: 1,
                    pressure: 1.0
                ) {
                    NSApp.postEvent(move, atStart: false)
                }
            }
        }
        let upTimer = Timer(timeInterval: 0.26, repeats: false) { _ in
            MainActor.assumeIsolated {
                let ts = ProcessInfo.processInfo.systemUptime
                if let up = NSEvent.mouseEvent(
                    with: .leftMouseUp,
                    location: destination,
                    modifierFlags: [],
                    timestamp: ts,
                    windowNumber: winNum,
                    context: nil,
                    eventNumber: 11,
                    clickCount: 1,
                    pressure: 0.0
                ) {
                    NSApp.postEvent(up, atStart: false)
                }
            }
        }
        RunLoop.main.add(moveTimer, forMode: .common)
        RunLoop.main.add(upTimer, forMode: .common)

        let ts = ProcessInfo.processInfo.systemUptime
        let down = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: start,
            modifierFlags: [],
            timestamp: ts,
            windowNumber: winNum,
            context: nil,
            eventNumber: 8,
            clickCount: 1,
            pressure: 1.0
        )!
        let drag = NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: dragKick,
            modifierFlags: [],
            timestamp: ts + 0.02,
            windowNumber: winNum,
            context: nil,
            eventNumber: 9,
            clickCount: 1,
            pressure: 1.0
        )!
        window.sendEvent(down)
        window.sendEvent(drag)
        return waitUntil(timeout: 2.0, condition: condition)
    }

    func testNoteDragItemPayloadRoundTripAndRejectsForeignData() throws {
        let item = NoteDragItem(vaultPath: "/tmp/vault", noteID: "Inbox/Spec.md")
        let encoded = try item.encodedPayload()
        let decoded = try NoteDragItem.decodePayload(encoded)
        XCTAssertEqual(decoded, item)

        XCTAssertThrowsError(try NoteDragItem.decodePayload(Data("plain text".utf8)))
        let rawJSON = try JSONEncoder().encode(item)
        XCTAssertThrowsError(try NoteDragItem.decodePayload(rawJSON))
    }

    func testNoteDragItemTransferableRoundTripThroughNSItemProvider() async throws {
        let item = NoteDragItem(vaultPath: "/tmp/vault", noteID: "Inbox/Spec.md")
        let provider = NSItemProvider()
        provider.register(item)

        XCTAssertTrue(provider.registeredTypeIdentifiers.contains("public.data"))
        XCTAssertFalse(provider.registeredTypeIdentifiers.contains("public.json"))

        let loaded: NoteDragItem = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: NoteDragItem.self) { result in
                continuation.resume(with: result)
            }
        }
        XCTAssertEqual(loaded, item)
    }

    func testThreePaneClickSelectsAndDragMovesNoteOntoFolderAndArchive() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["SLATE_RUN_LIVE_DND_TESTS"] == "1",
            "Set SLATE_RUN_LIVE_DND_TESTS=1 to run live CoreDrag WindowServer smoke tests"
        )
        try writeNote("Inbox/Alpha.md", content: "# Alpha\nFirst note\n")
        try writeNote("Inbox/Beta.md", content: "# Beta\nSecond note\n")
        try writeNote("Projects/Existing.md", content: "# Existing\n")

        let store = makeStore()
        store.useThreePaneLayout = true
        store.sidebarSection = .notes
        store.selectedFolderPath = "Inbox"
        store.noteListSortOrder = .titleAscending
        store.selectedNoteID = nil

        let palette = Palette.resolve(style: store.themeStyle, scheme: .light)
        let view = HStack(spacing: 0) {
            SidebarView(store: store, palette: palette)
                .frame(width: 228)
            NoteListPaneView(store: store, palette: palette)
                .frame(width: 280)
        }
        .frame(width: 508, height: 500)

        let window = hostInWindow(view, size: NSSize(width: 508, height: 500))
        defer { window.orderOut(nil) }

        // Window coordinates have y=0 at bottom, height=500.
        // NoteListPaneView header is 46pt + 1pt hairline + 6pt top padding -> first card center is ~y=420,
        // second card center is ~y=356.
        let firstCardPoint = NSPoint(x: 340, y: 420)
        let secondCardPoint = NSPoint(x: 340, y: 356)

        // SidebarView vertical layout from top (y=500):
        // vaultModeHeader: 12+32+10 = 54pt (y=446)
        // search button: 36+10 = 46pt (y=400)
        // section rows: All Notes (36pt, y=382), Recent (36+2=38pt, y=344), Archive (36+2=38pt, y=306)
        // + 8pt bottom padding + 1pt hairline + 8pt scroll padding = 17pt (top of folder list ~y=269)
        // Root folders sorted alphabetically: Inbox (y~251), Projects (y~213).
        let archiveSectionPoint = NSPoint(x: 114, y: 306)
        let projectsFolderPoint = NSPoint(x: 114, y: 213)

        // 1. Clicking selects Alpha.
        simulateClick(in: window, at: firstCardPoint)
        XCTAssertEqual(store.selectedNoteID, "Inbox/Alpha.md")

        // 2. Dragging unselected Beta onto Projects moves it on disk.
        let movedBeta = simulateDragAndDrop(in: window, from: secondCardPoint, to: projectsFolderPoint) {
            FileManager.default.fileExists(atPath: self.vaultRoot.appendingPathComponent("Projects/Beta.md").path)
        }
        XCTAssertTrue(
            movedBeta,
            "Expected Inbox/Beta.md to be moved into Projects/ via SwiftUI drag-and-drop"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: vaultRoot.appendingPathComponent("Inbox/Beta.md").path)
        )

        // 3. Dragging Alpha onto Archive section archives it on disk.
        let archivedAlpha = simulateDragAndDrop(in: window, from: firstCardPoint, to: archiveSectionPoint) {
            FileManager.default.fileExists(atPath: self.vaultRoot.appendingPathComponent("_archive/Inbox/Alpha.md").path)
        }
        XCTAssertTrue(
            archivedAlpha,
            "Expected Inbox/Alpha.md to be archived via SwiftUI drag-and-drop onto Archive section"
        )
    }

    func testTwoPaneSidebarClickSelectsAndDragMovesFolderNote() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["SLATE_RUN_LIVE_DND_TESTS"] == "1",
            "Set SLATE_RUN_LIVE_DND_TESTS=1 to run live CoreDrag WindowServer smoke tests"
        )
        try writeNote("Inbox/Alpha.md", content: "# Alpha\n")
        try writeNote("Projects/Existing.md", content: "# Existing\n")

        let store = makeStore()
        store.useThreePaneLayout = false
        store.sidebarSection = .notes
        store.expandedFolders = ["Inbox"]
        store.selectedNoteID = nil

        let palette = Palette.resolve(style: store.themeStyle, scheme: .light)
        let view = SidebarView(store: store, palette: palette)
            .frame(width: 268, height: 500)

        let window = hostInWindow(view, size: NSSize(width: 268, height: 500))
        defer { window.orderOut(nil) }

        // Folder list starts ~y=269:
        // Inbox header (36pt, y~251), Inbox/Alpha.md note row (36pt, y~213), Projects header (36pt, y~175).
        let inboxNotePoint = NSPoint(x: 134, y: 213)
        let projectsHeaderPoint = NSPoint(x: 134, y: 175)

        simulateClick(in: window, at: inboxNotePoint)
        XCTAssertEqual(store.selectedNoteID, "Inbox/Alpha.md")

        let movedAlpha = simulateDragAndDrop(in: window, from: inboxNotePoint, to: projectsHeaderPoint) {
            FileManager.default.fileExists(atPath: self.vaultRoot.appendingPathComponent("Projects/Alpha.md").path)
        }
        XCTAssertTrue(
            movedAlpha,
            "Expected Inbox/Alpha.md to move to Projects/ in 2-pane sidebar drag-and-drop"
        )
    }
}
