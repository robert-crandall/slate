import XCTest
@testable import NotesApp

@MainActor
final class VaultStoreNoteMoveTests: XCTestCase {
    private var tempRoot: URL!
    private var vaultRoot: URL!
    private var trashRoot: URL!
    private var defaultsSuiteName: String!
    private var testDefaults: UserDefaults!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("slate-note-move-tests-\(UUID().uuidString)")
        vaultRoot = tempRoot.appendingPathComponent("vault")
        trashRoot = tempRoot.appendingPathComponent("trash")
        try FileManager.default.createDirectory(at: vaultRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)

        defaultsSuiteName = "app.slate.notemove.tests.\(UUID().uuidString)"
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

    @discardableResult
    private func writeNote(_ relPath: String, content: String = "# Note\n", in root: URL? = nil) throws -> URL {
        let base = root ?? vaultRoot!
        let url = base.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func makeStore(
        vault: URL? = nil,
        flushTimeout: Duration = .seconds(2),
        flushEditor: ((@escaping @MainActor (Bool) -> Void) -> Void)? = nil
    ) -> VaultStore {
        let trashDir = trashRoot!
        return VaultStore(
            initialVaultURL: vault ?? vaultRoot,
            defaults: testDefaults,
            startWatching: false,
            flushTimeout: flushTimeout,
            flushEditor: flushEditor,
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

    func testMoveSelectedNoteFlushesPendingEditsSyncsThreePaneAndUndoes() throws {
        try writeNote("Inbox/Spec.md", content: "# Spec\n")
        try writeNote("Projects/Alpha/Existing.md", content: "# Existing\n")

        let store = makeStore()
        store.useThreePaneLayout = true
        store.selectedFolderPath = "Inbox"

        let spec = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Inbox/Spec.md" }))
        store.selectNote(spec)
        store.updateEditorText("# Spec\nUnsaved edits before drag\n")

        let accepted = store.handleNoteDrop([store.makeDragItem(for: spec)], onto: .folder("Projects/Alpha"))
        XCTAssertTrue(accepted)

        let movedURL = vaultRoot.appendingPathComponent("Projects/Alpha/Spec.md")
        XCTAssertEqual(try String(contentsOf: movedURL, encoding: .utf8), "# Spec\nUnsaved edits before drag\n")
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Inbox/Spec.md")))
        XCTAssertEqual(store.selectedNoteID, "Projects/Alpha/Spec.md")
        XCTAssertEqual(store.selectedFolderPath, "Projects/Alpha")
        XCTAssertTrue(store.expandedFolders.contains("Projects"))
        XCTAssertTrue(store.expandedFolders.contains("Projects/Alpha"))

        // Edit the moved note, then click 1-click Undo -> edit must flush and note returns to Inbox.
        store.updateEditorText("# Spec\nEdits after move\n")
        let undo = try XCTUnwrap(store.toast?.undoAction)
        undo()

        let restoredURL = vaultRoot.appendingPathComponent("Inbox/Spec.md")
        XCTAssertEqual(try String(contentsOf: restoredURL, encoding: .utf8), "# Spec\nEdits after move\n")
        XCTAssertFalse(FolderMover.itemExists(at: movedURL))
        XCTAssertEqual(store.selectedNoteID, "Inbox/Spec.md")
        XCTAssertEqual(store.selectedFolderPath, "Inbox")
    }

    func testMoveUnselectedNotePreservesCurrentSelection() throws {
        try writeNote("Inbox/Active.md", content: "# Active\n")
        try writeNote("Inbox/Other.md", content: "# Other\n")
        try writeNote("Work/Keep.md", content: "# Keep\n")

        let store = makeStore()
        let active = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Inbox/Active.md" }))
        let other = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Inbox/Other.md" }))
        store.selectNote(active)

        let accepted = store.handleNoteDrop([store.makeDragItem(for: other)], onto: .folder("Work"))
        XCTAssertTrue(accepted)
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Work/Other.md")))
        XCTAssertEqual(store.selectedNoteID, "Inbox/Active.md")
        XCTAssertTrue(store.expandedFolders.contains("Work"))
    }

    func testDropOnSameFolderIsNoOpWithoutFlushingOrToast() throws {
        try writeNote("Inbox/Spec.md", content: "# Spec\n")
        try writeNote("RootNote.md", content: "# Root\n")
        try writeNote("_archive/ArchivedLoose.md", content: "# Archived\n")

        var flushCount = 0
        let store = makeStore(flushEditor: { completion in
            flushCount += 1
            completion(true)
        })

        let spec = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Inbox/Spec.md" }))
        let rootNote = try XCTUnwrap(store.allNotes.first(where: { $0.id == "RootNote.md" }))
        let archivedLoose = try XCTUnwrap(store.allNotes.first(where: { $0.id == "_archive/ArchivedLoose.md" }))

        XCTAssertFalse(store.handleNoteDrop([store.makeDragItem(for: spec)], onto: .folder("Inbox")))
        XCTAssertFalse(store.handleNoteDrop([store.makeDragItem(for: rootNote)], onto: .notesSection))
        XCTAssertFalse(store.handleNoteDrop([store.makeDragItem(for: archivedLoose)], onto: .archiveSection))
        XCTAssertEqual(flushCount, 0)
        XCTAssertNil(store.toast)
    }

    func testDropOnNotesAndArchiveSectionsMatchesArchiveUnarchiveSemantics() throws {
        try writeNote("Projects/Plan.md", content: "# Plan\n")
        try writeNote("Inbox/Stay.md", content: "# Stay\n")
        try writeNote("_archive/Legacy/Old.md", content: "# Old\n")

        let store = makeStore()
        let plan = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Plan.md" }))
        store.selectNote(plan)

        // Active note dropped on Archive section -> archives preserving folder structure & selects fallback.
        XCTAssertTrue(store.handleNoteDrop([store.makeDragItem(for: plan)], onto: .archiveSection))
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive/Projects/Plan.md")))
        XCTAssertEqual(store.selectedNoteID, "Inbox/Stay.md")

        // Archived note dropped on Notes section -> restores to original folder & follows selection.
        let archivedPlan = try XCTUnwrap(store.allNotes.first(where: { $0.id == "_archive/Projects/Plan.md" }))
        store.selectNote(archivedPlan)
        XCTAssertTrue(store.handleNoteDrop([store.makeDragItem(for: archivedPlan)], onto: .notesSection))
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Plan.md")))
        XCTAssertEqual(store.selectedNoteID, "Projects/Plan.md")

        // Active note in folder dropped on Notes section -> moves to Vault Root.
        let restoredPlan = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Plan.md" }))
        XCTAssertTrue(store.handleNoteDrop([store.makeDragItem(for: restoredPlan)], onto: .notesSection))
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Plan.md")))
        XCTAssertEqual(store.selectedNoteID, "Plan.md")

        // Archived note in subfolder dropped on Archive section -> moves to _archive root.
        let old = try XCTUnwrap(store.allNotes.first(where: { $0.id == "_archive/Legacy/Old.md" }))
        XCTAssertTrue(store.handleNoteDrop([store.makeDragItem(for: old)], onto: .archiveSection))
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive/Old.md")))
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive/Legacy")))
    }

    func testDropRejectsCrossVaultAndStaleNoteIDs() throws {
        try writeNote("Inbox/Spec.md", content: "# Spec\n")
        try writeNote("Work/Keep.md", content: "# Keep\n")

        let store = makeStore()
        let foreignItem = NoteDragItem(vaultPath: "/tmp/some-other-vault", noteID: "Inbox/Spec.md")
        let staleItem = NoteDragItem(vaultPath: store.canonicalVaultPath, noteID: "Inbox/Deleted.md")

        XCTAssertFalse(store.handleNoteDrop([foreignItem], onto: .folder("Work")))
        XCTAssertFalse(store.handleNoteDrop([staleItem], onto: .folder("Work")))
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Inbox/Spec.md")))
        XCTAssertNil(store.toast)
    }

    func testMoveNoteCollisionNeverOverwritesAndUndoHandlesMissingFile() throws {
        try writeNote("Inbox/Guide.md", content: "# Inbox Guide\n")
        try writeNote("Work/Guide.md", content: "# Work Guide\n")

        let store = makeStore()
        let guide = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Inbox/Guide.md" }))

        store.moveNote(guide, toFolder: "Work")

        XCTAssertEqual(try String(contentsOf: vaultRoot.appendingPathComponent("Work/Guide.md"), encoding: .utf8), "# Work Guide\n")
        XCTAssertEqual(try String(contentsOf: vaultRoot.appendingPathComponent("Work/Guide 2.md"), encoding: .utf8), "# Inbox Guide\n")
        XCTAssertTrue(store.toast?.text.contains("Guide 2") == true)

        // Delete the moved note externally before Undo -> graceful toast, no crash.
        let undo = try XCTUnwrap(store.toast?.undoAction)
        try FileManager.default.removeItem(at: vaultRoot.appendingPathComponent("Work/Guide 2.md"))
        undo()

        XCTAssertTrue(store.toast?.text.contains("Could not undo") == true)
        XCTAssertNil(store.errorBanner)
    }

    func testMoveNoteBlockedByFlushFailureAndUnsafeSymlinkDestination() throws {
        try writeNote("Inbox/Spec.md", content: "# Spec\n")
        let outsideDir = tempRoot.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: vaultRoot.appendingPathComponent("EvilLink"),
            withDestinationURL: outsideDir
        )

        let failingStore = makeStore(flushEditor: { completion in
            completion(false)
        })
        let spec1 = try XCTUnwrap(failingStore.allNotes.first(where: { $0.id == "Inbox/Spec.md" }))
        failingStore.moveNote(spec1, toFolder: "Work")
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Inbox/Spec.md")))
        XCTAssertNotNil(failingStore.errorBanner)

        let safeStore = makeStore()
        let spec2 = try XCTUnwrap(safeStore.allNotes.first(where: { $0.id == "Inbox/Spec.md" }))
        safeStore.moveNote(spec2, toFolder: "EvilLink")
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Inbox/Spec.md")))
        XCTAssertNotNil(safeStore.errorBanner)
        XCTAssertNil(safeStore.errorBanner?.retryAction)
    }

    func testMovePreservesParentFolderFilterAndUndoRestoresAllNotesView() throws {
        try writeNote("Projects/A/Spec.md", content: "# Spec\n")
        try writeNote("Projects/B/Other.md", content: "# Other\n")

        let store = makeStore()
        store.useThreePaneLayout = true
        store.sidebarSection = .notes
        store.selectedFolderPath = "Projects"
        let spec = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/A/Spec.md" }))
        store.selectNote(spec)

        XCTAssertTrue(store.handleNoteDrop([store.makeDragItem(for: spec)], onto: .folder("Projects/B")))
        XCTAssertEqual(store.selectedNoteID, "Projects/B/Spec.md")
        XCTAssertEqual(store.selectedFolderPath, "Projects")

        // Also verify moving from unfiltered All Notes (selectedFolderPath == nil) and undoing restores nil.
        store.selectedFolderPath = nil
        let movedSpec = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/B/Spec.md" }))
        XCTAssertTrue(store.handleNoteDrop([store.makeDragItem(for: movedSpec)], onto: .folder("Projects/A")))
        store.selectedFolderPath = "Projects/A"
        let undo = try XCTUnwrap(store.toast?.undoAction)
        undo()

        XCTAssertEqual(store.selectedNoteID, "Projects/B/Spec.md")
        XCTAssertNil(store.selectedFolderPath)
    }

    func testSectionDropsSwitchSectionAndEnforceArchiveSymlinkSafety() throws {
        try writeNote("_archive/Inbox/Old.md", content: "# Old\n")
        let store = makeStore()
        store.useThreePaneLayout = true
        store.sidebarSection = .archive
        let archived = try XCTUnwrap(store.allNotes.first(where: { $0.id == "_archive/Inbox/Old.md" }))
        store.selectNote(archived)

        XCTAssertTrue(store.handleNoteDrop([store.makeDragItem(for: archived)], onto: .notesSection))
        XCTAssertEqual(store.sidebarSection, .notes)
        XCTAssertEqual(store.selectedNoteID, "Inbox/Old.md")

        // Replace _archive with a symlink pointing outside the vault; dropping onto Archive must fail safely.
        let outsideDir = tempRoot.appendingPathComponent("outside-archive")
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        let archiveURL = vaultRoot.appendingPathComponent("_archive")
        if FolderMover.itemExists(at: archiveURL) {
            try FileManager.default.removeItem(at: archiveURL)
        }
        try FileManager.default.createSymbolicLink(at: archiveURL, withDestinationURL: outsideDir)

        let restored = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Inbox/Old.md" }))
        XCTAssertTrue(store.handleNoteDrop([store.makeDragItem(for: restored)], onto: .archiveSection))
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Inbox/Old.md")))
        XCTAssertNotNil(store.errorBanner)
        XCTAssertNil(store.errorBanner?.retryAction)
    }

    func testArchiveDropPreservesThreePaneFolderFilterWhenSiblingRemains() throws {
        try writeNote("Projects/A.md", content: "# A\n")
        try writeNote("Projects/B.md", content: "# B\n")
        try writeNote("Inbox/Newest.md", content: "# Newest\n")
        // Ensure Inbox/Newest.md has the newest modification date so reloadVault's global fallback would pick it.
        let future = Date().addingTimeInterval(60)
        try FileManager.default.setAttributes(
            [.modificationDate: future],
            ofItemAtPath: vaultRoot.appendingPathComponent("Inbox/Newest.md").path
        )

        let store = makeStore()
        store.useThreePaneLayout = true
        store.sidebarSection = .notes
        store.selectedFolderPath = "Projects"
        let noteA = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/A.md" }))
        store.selectNote(noteA)

        XCTAssertTrue(store.handleNoteDrop([store.makeDragItem(for: noteA)], onto: .archiveSection))
        XCTAssertEqual(store.selectedFolderPath, "Projects")
        XCTAssertEqual(store.selectedNoteID, "Projects/B.md")
    }
}
