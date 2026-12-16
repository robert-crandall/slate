import XCTest
@testable import NotesApp

@MainActor
final class VaultStoreFolderTests: XCTestCase {
    private var tempRoot: URL!
    private var vaultRoot: URL!
    private var trashRoot: URL!
    private var defaultsSuiteName: String!
    private var testDefaults: UserDefaults!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("slate-vault-store-tests-\(UUID().uuidString)")
        vaultRoot = tempRoot.appendingPathComponent("vault")
        trashRoot = tempRoot.appendingPathComponent("trash")
        try FileManager.default.createDirectory(at: vaultRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)

        defaultsSuiteName = "app.slate.tests.\(UUID().uuidString)"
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

    func testArchiveFolderAndUndoFlushesPendingEditsAndPreservesSiblingPrefix() throws {
        try writeNote("Projects/Alpha/Spec.md", content: "# Spec\n")
        try writeNote("Projects/Alpha/Sub/Deep.md", content: "# Deep\n")
        try writeNote("Projects/Alpha 2/Other.md", content: "# Other\n")

        let store = makeStore()
        store.useThreePaneLayout = true
        store.expandedFolders = ["Projects", "Projects/Alpha", "Projects/Alpha 2"]
        store.selectedFolderPath = "Projects/Alpha"

        let spec = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Alpha/Spec.md" }))
        store.selectNote(spec)
        // Unsaved pending edit in open note inside folder being archived.
        store.updateEditorText("# Spec\nUnsaved edits\n")

        store.archiveFolder("Projects/Alpha")

        // Pending edit must have flushed before moving to _archive/.
        let archivedSpecURL = vaultRoot.appendingPathComponent("_archive/Projects/Alpha/Spec.md")
        XCTAssertEqual(try String(contentsOf: archivedSpecURL, encoding: .utf8), "# Spec\nUnsaved edits\n")
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Alpha")))

        // Folder tree & state updated; shared-prefix sibling "Projects/Alpha 2" expansion untouched.
        XCTAssertNil(store.selectedFolderPath)
        XCTAssertFalse(store.expandedFolders.contains("Projects/Alpha"))
        XCTAssertTrue(store.expandedFolders.contains("Projects/Alpha 2"))
        XCTAssertEqual(store.archivedRootFolders.map(\.id), ["_archive/Projects"])
        XCTAssertEqual(store.archivedRootFolders.first?.subfolders.map(\.id), ["_archive/Projects/Alpha"])
        XCTAssertEqual(store.selectedNoteID, "Projects/Alpha 2/Other.md")

        // Edit the replacement note, then click Undo -> replacement edit must flush too!
        store.updateEditorText("# Other\nKeep this edit\n")
        let undo = try XCTUnwrap(store.toast?.undoAction)
        undo()

        XCTAssertEqual(
            try String(contentsOf: vaultRoot.appendingPathComponent("Projects/Alpha 2/Other.md"), encoding: .utf8),
            "# Other\nKeep this edit\n"
        )
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Alpha/Spec.md")))
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Alpha/Sub/Deep.md")))
        XCTAssertEqual(store.selectedFolderPath, "Projects/Alpha")
        XCTAssertTrue(store.archivedRootFolders.isEmpty)
    }

    func testUnarchiveFolderFollowsSelectedNoteAndSwitchesToActiveFolder() throws {
        try writeNote("_archive/Projects/Old/Plan.md", content: "# Plan\n")
        try writeNote("Inbox/Active.md", content: "# Active\n")

        let store = makeStore()
        store.useThreePaneLayout = true
        store.sidebarSection = .archive
        store.selectedFolderPath = "_archive/Projects/Old"

        let archivedPlan = try XCTUnwrap(store.allNotes.first(where: { $0.id == "_archive/Projects/Old/Plan.md" }))
        store.selectNote(archivedPlan)

        store.unarchiveFolder("_archive/Projects/Old")

        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Old/Plan.md")))
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive/Projects/Old")))
        XCTAssertEqual(store.selectedNoteID, "Projects/Old/Plan.md")
        XCTAssertEqual(store.sidebarSection, .notes)
        XCTAssertEqual(store.selectedFolderPath, "Projects/Old")

        // Undo re-archives cleanly.
        let undo = try XCTUnwrap(store.toast?.undoAction)
        undo()
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive/Projects/Old/Plan.md")))
        XCTAssertEqual(store.sidebarSection, .archive)
        XCTAssertEqual(store.selectedFolderPath, "_archive/Projects/Old")
    }

    func testDeleteActiveAndArchivedFoldersToTrashWithUndoAndMerge() throws {
        try writeNote("Projects/Temp/One.md", content: "# One\n")
        try writeNote("_archive/Legacy/Old.md", content: "# Old\n")
        try writeNote("Inbox/Keep.md", content: "# Keep\n")

        let store = makeStore()
        store.useThreePaneLayout = true
        store.selectedFolderPath = "Projects/Temp"

        store.deleteFolder("Projects/Temp")
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Temp")))
        XCTAssertNil(store.selectedFolderPath)

        // Recreate Projects/Temp with a brand new note before hitting Undo.
        try writeNote("Projects/Temp/New.md", content: "# New\n")
        let undoActive = try XCTUnwrap(store.toast?.undoAction)
        undoActive()

        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Temp/One.md")))
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Temp/New.md")))
        XCTAssertEqual(store.selectedFolderPath, "Projects/Temp")

        // Delete archived folder to Trash and Undo.
        store.sidebarSection = .archive
        store.selectedFolderPath = "_archive/Legacy"
        store.deleteFolder("_archive/Legacy")
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive/Legacy")))
        XCTAssertTrue(store.archivedRootFolders.isEmpty)

        let undoArchived = try XCTUnwrap(store.toast?.undoAction)
        undoArchived()
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive/Legacy/Old.md")))
        XCTAssertEqual(store.sidebarSection, .archive)
        XCTAssertEqual(store.selectedFolderPath, "_archive/Legacy")
    }

    func testFlushFailureTimeoutAndLateCallbackPreventFolderMutation() async throws {
        try writeNote("Projects/Alpha/Note.md", content: "# Note\n")

        // 1. Explicit flush failure aborts mutation.
        let failingStore = makeStore(flushEditor: { completion in
            completion(false)
        })
        failingStore.archiveFolder("Projects/Alpha")
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Alpha/Note.md")))
        XCTAssertNotNil(failingStore.errorBanner)

        // 2. Flush timeout aborts mutation and ignores a late completion(true).
        var capturedCompletion: (@MainActor (Bool) -> Void)?
        let timeoutStore = makeStore(
            flushTimeout: .milliseconds(40),
            flushEditor: { completion in
                capturedCompletion = completion
            }
        )
        timeoutStore.archiveFolder("Projects/Alpha")
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertNotNil(timeoutStore.errorBanner)
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Alpha/Note.md")))

        // Firing the stale completion after timeout must be a no-op.
        capturedCompletion?(true)
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Alpha/Note.md")))
    }

    func testVaultSwitchDuringAsyncFlushCancelsFolderOperation() throws {
        try writeNote("Projects/Alpha/Note.md", content: "# Note\n")
        let otherVault = tempRoot.appendingPathComponent("other-vault")
        try FileManager.default.createDirectory(at: otherVault, withIntermediateDirectories: true)
        try writeNote("Projects/Alpha/OtherNote.md", content: "# Other\n", in: otherVault)

        var pendingFlush: (@MainActor (Bool) -> Void)?
        let store = makeStore(flushEditor: { completion in
            pendingFlush = completion
        })
        store.archiveFolder("Projects/Alpha")

        // Simulate vault switching before async flush finishes.
        store.vaultURL = otherVault
        store.reloadVault()
        pendingFlush?(true)

        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Alpha/Note.md")))
        XCTAssertTrue(FolderMover.itemExists(at: otherVault.appendingPathComponent("Projects/Alpha/OtherNote.md")))
    }

    func testArchiveFilteringCrossSectionNavigationAndAncestorExpansion() throws {
        try writeNote("Projects/Active/A.md", content: "# A\n")
        try writeNote("_archive/Work/Q1/Report.md", content: "# Report\n")
        try writeNote("_archive/Work/Q2/Summary.md", content: "# Summary\n")
        try writeNote("_archive/Loose.md", content: "# Loose\n")

        let store = makeStore()
        store.useThreePaneLayout = true
        store.sidebarSection = .notes
        store.selectedFolderPath = "Projects/Active"

        // Switching to .archive clears incompatible active selectedFolderPath.
        store.sidebarSection = .archive
        XCTAssertNil(store.selectedFolderPath)
        XCTAssertEqual(store.notesForMiddlePane.count, 3)

        // Filtering .archive by archived folder returns only that folder's notes.
        store.selectedFolderPath = "_archive/Work/Q1"
        XCTAssertEqual(store.notesForMiddlePane.map(\.id), ["_archive/Work/Q1/Report.md"])

        // Selecting an archived note in another folder expands its archived ancestors and updates filter.
        let q2Note = try XCTUnwrap(store.allNotes.first(where: { $0.id == "_archive/Work/Q2/Summary.md" }))
        store.selectNote(q2Note)
        XCTAssertTrue(store.expandedFolders.contains("_archive/Work"))
        XCTAssertTrue(store.expandedFolders.contains("_archive/Work/Q2"))
        XCTAssertEqual(store.selectedFolderPath, "_archive/Work/Q2")

        // Loose archived notes live in archivedLooseNotes without creating an "_archive" folder node.
        XCTAssertEqual(store.archivedLooseNotes.map(\.id), ["_archive/Loose.md"])
        XCTAssertEqual(store.archivedRootFolders.map(\.id), ["_archive/Work"])
    }

    func testAsyncFlushSuccessCompletesArchiveAndUndo() throws {
        try writeNote("Projects/Alpha/Spec.md", content: "# Spec\n")
        var pendingCallbacks: [@MainActor (Bool) -> Void] = []
        let store = makeStore(flushEditor: { completion in
            pendingCallbacks.append(completion)
        })

        store.archiveFolder("Projects/Alpha")
        XCTAssertEqual(pendingCallbacks.count, 1)
        // Must not move until flush completes.
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Alpha/Spec.md")))

        pendingCallbacks.removeFirst()(true)
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive/Projects/Alpha/Spec.md")))
        let undo = try XCTUnwrap(store.toast?.undoAction)

        undo()
        XCTAssertEqual(pendingCallbacks.count, 1)
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive/Projects/Alpha/Spec.md")))

        pendingCallbacks.removeFirst()(true)
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Alpha/Spec.md")))
    }

    func testDeleteArchivedFolderInArchiveSectionSelectsArchivedFallback() throws {
        try writeNote("Inbox/Active.md", content: "# Active\n")
        try writeNote("_archive/OldA/One.md", content: "# One\n")
        try writeNote("_archive/OldB/Two.md", content: "# Two\n")

        let store = makeStore()
        store.useThreePaneLayout = true
        store.sidebarSection = .archive
        store.selectedFolderPath = "_archive/OldA"
        let openArchived = try XCTUnwrap(store.allNotes.first(where: { $0.id == "_archive/OldA/One.md" }))
        store.selectNote(openArchived)

        store.deleteFolder("_archive/OldA")
        // Stays within Archive rather than jumping to active Inbox/Active.md.
        XCTAssertEqual(store.selectedNoteID, "_archive/OldB/Two.md")

        // Deleting the last archived folder clears selection rather than selecting an active note.
        store.deleteFolder("_archive/OldB")
        XCTAssertNil(store.selectedNoteID)
    }

    func testFailedWebPersistBlocksFolderArchiveEvenAfterSwitchingNotes() throws {
        try writeNote("Projects/Alpha/A.md", content: "# A\n")
        try writeNote("Inbox/B.md", content: "# B\n")

        let store = makeStore()
        let noteA = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Alpha/A.md" }))
        let noteB = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Inbox/B.md" }))
        store.selectNote(noteA)

        // Make Projects/Alpha read-only so atomic write in handleWebEditorContentChanged fails.
        let alphaDir = vaultRoot.appendingPathComponent("Projects/Alpha")
        let fileA = alphaDir.appendingPathComponent("A.md")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: alphaDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: alphaDir.path)
        }
        store.handleWebEditorContentChanged(path: noteA.id, markdown: "# A\nFailed edit\n", headings: [], wordCount: 3, lineCount: 2)
        XCTAssertNotNil(store.errorBanner)

        // Switching to note B and dismissing the banner must still block archiving with a new retryable banner.
        store.selectNote(noteB)
        store.errorBanner = nil

        // Restore write permission so retry can persist A.md and complete the archive.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: alphaDir.path)

        store.archiveFolder("Projects/Alpha")
        XCTAssertTrue(FolderMover.itemExists(at: fileA))
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive/Projects/Alpha")))
        let retry = try XCTUnwrap(store.errorBanner?.retryAction)

        // Unrelated folder archiving is NOT blocked by Projects/Alpha/A.md's failed draft.
        store.archiveFolder("Inbox")
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive/Inbox/B.md")))

        // Saving newer content to A.md before clicking the old Retry must NOT be overwritten by the stale draft.
        store.handleWebEditorContentChanged(path: noteA.id, markdown: "# A\nNewer saved edit\n", headings: [], wordCount: 4, lineCount: 2)
        retry()
        let archivedA = vaultRoot.appendingPathComponent("_archive/Projects/Alpha/A.md")
        XCTAssertEqual(try String(contentsOf: archivedA, encoding: .utf8), "# A\nNewer saved edit\n")
    }

    func testFailedDraftRetryRecoversDraftBeforeArchivingAndRemainsBlockedWhileUnwritable() throws {
        try writeNote("Projects/Beta/B.md", content: "# B\n")
        try writeNote("Inbox/Other.md", content: "# Other\n")

        let store = makeStore()
        let noteB = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Beta/B.md" }))
        let other = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Inbox/Other.md" }))
        store.selectNote(noteB)

        let betaDir = vaultRoot.appendingPathComponent("Projects/Beta")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: betaDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: betaDir.path)
        }

        store.handleWebEditorContentChanged(path: noteB.id, markdown: "# B\nRecovered draft\n", headings: [], wordCount: 3, lineCount: 2)
        store.selectNote(other)

        store.archiveFolder("Projects/Beta")
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive/Projects/Beta")))
        let firstRetry = try XCTUnwrap(store.errorBanner?.retryAction)

        // Retrying while still unwritable keeps the move blocked and still offers Retry.
        firstRetry()
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive/Projects/Beta")))
        let secondRetry = try XCTUnwrap(store.errorBanner?.retryAction)

        // Restoring write permissions lets Retry persist the retained draft and complete the archive.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: betaDir.path)
        secondRetry()
        let archivedB = vaultRoot.appendingPathComponent("_archive/Projects/Beta/B.md")
        XCTAssertEqual(try String(contentsOf: archivedB, encoding: .utf8), "# B\nRecovered draft\n")
    }

    func testUndoReopensRenamedOriginalNoteWhenOriginalPathWasRecreated() throws {
        try writeNote("Projects/Alpha/Plan.md", content: "# Original Plan\n")
        try writeNote("Inbox/Other.md", content: "# Other\n")

        let store = makeStore()
        let plan = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Alpha/Plan.md" }))
        store.selectNote(plan)

        store.archiveFolder("Projects/Alpha")
        let undo = try XCTUnwrap(store.toast?.undoAction)

        // Recreate Plan.md with different content before clicking Undo.
        try writeNote("Projects/Alpha/Plan.md", content: "# Replacement Plan\n")
        undo()

        // Both files survive and the editor reopens the recovered original ("Plan 2.md"), not the replacement.
        XCTAssertEqual(store.selectedNoteID, "Projects/Alpha/Plan 2.md")
        XCTAssertEqual(
            try String(contentsOf: vaultRoot.appendingPathComponent("Projects/Alpha/Plan.md"), encoding: .utf8),
            "# Replacement Plan\n"
        )
        XCTAssertEqual(
            try String(contentsOf: vaultRoot.appendingPathComponent("Projects/Alpha/Plan 2.md"), encoding: .utf8),
            "# Original Plan\n"
        )
    }

    func testThreePaneParentFolderStaysSelectedWhenArchivingSubfolder() throws {
        try writeNote("Projects/Alpha/Spec.md", content: "# Spec\n")
        try writeNote("Projects/Beta/Plan.md", content: "# Plan\n")
        try writeNote("Inbox/Newest.md", content: "# Newest\n")

        let store = makeStore()
        store.useThreePaneLayout = true
        store.sidebarSection = .notes
        store.selectedFolderPath = "Projects"
        let spec = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Alpha/Spec.md" }))
        store.selectNote(spec)

        store.archiveFolder("Projects/Alpha")

        // Stays inside "Projects" and picks sibling "Projects/Beta/Plan.md" instead of jumping to "Inbox".
        XCTAssertEqual(store.selectedFolderPath, "Projects")
        XCTAssertEqual(store.selectedNoteID, "Projects/Beta/Plan.md")

        // Undo reopens "Projects/Alpha/Spec.md".
        let undo = try XCTUnwrap(store.toast?.undoAction)
        undo()
        XCTAssertEqual(store.selectedNoteID, "Projects/Alpha/Spec.md")
    }

    func testTwoPaneRestoreSwitchesFromArchiveToNotesWhenFollowingOpenNote() throws {
        try writeNote("_archive/Projects/Old/Plan.md", content: "# Plan\n")
        try writeNote("Inbox/Active.md", content: "# Active\n")

        let store = makeStore()
        store.useThreePaneLayout = false
        store.sidebarSection = .archive
        let archived = try XCTUnwrap(store.allNotes.first(where: { $0.id == "_archive/Projects/Old/Plan.md" }))
        store.selectNote(archived)

        store.unarchiveFolder("_archive/Projects/Old")

        XCTAssertEqual(store.selectedNoteID, "Projects/Old/Plan.md")
        XCTAssertEqual(store.sidebarSection, .notes)
    }

    func testNoteArchiveUnarchiveAndDeleteWorkThroughAsyncFlush() throws {
        try writeNote("Inbox/One.md", content: "# One\n")
        try writeNote("Inbox/Two.md", content: "# Two\n")

        var pending: [@MainActor (Bool) -> Void] = []
        let store = makeStore(flushEditor: { completion in
            pending.append(completion)
        })
        let one = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Inbox/One.md" }))

        store.archiveNote(one)
        XCTAssertEqual(pending.count, 1)
        pending.removeFirst()(true)
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive/Inbox/One.md")))

        let archivedOne = try XCTUnwrap(store.allNotes.first(where: { $0.id == "_archive/Inbox/One.md" }))
        store.unarchiveNote(archivedOne)
        pending.removeFirst()(true)
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Inbox/One.md")))

        let restoredOne = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Inbox/One.md" }))
        store.deleteNote(restoredOne)
        pending.removeFirst()(true)
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Inbox/One.md")))

        let undoDelete = try XCTUnwrap(store.toast?.undoAction)
        undoDelete()
        pending.removeFirst()(true)
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Inbox/One.md")))
    }

    func testArchivedFolderWithRemainingAttachmentsStaysIndexedWhenLastNoteRestored() throws {
        try writeNote("Projects/Alpha/Spec.md", content: "# Spec\n")
        try writeNote("Projects/Alpha/diagram.png", content: "png-data")
        try writeNote("Inbox/Solo.md", content: "# Solo\n")

        let store = makeStore()
        store.useThreePaneLayout = true

        store.archiveFolder("Projects/Alpha")
        let archivedSpec = try XCTUnwrap(store.allNotes.first(where: { $0.id == "_archive/Projects/Alpha/Spec.md" }))
        store.unarchiveNote(archivedSpec)

        // Last Markdown note was restored, leaving only diagram.png in _archive/Projects/Alpha.
        XCTAssertTrue(store.archivedNotes.isEmpty)
        XCTAssertEqual(store.archivedRootFolders.map(\.id), ["_archive/Projects"])
        XCTAssertEqual(store.archivedRootFolders.first?.subfolders.map(\.id), ["_archive/Projects/Alpha"])

        // Selecting the attachment-only archived folder survives reloadVault and can be restored.
        store.sidebarSection = .archive
        store.selectedFolderPath = "_archive/Projects/Alpha"
        store.reloadVault()
        XCTAssertEqual(store.selectedFolderPath, "_archive/Projects/Alpha")

        store.unarchiveFolder("_archive/Projects/Alpha")
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Alpha/diagram.png")))
        XCTAssertTrue(store.archivedRootFolders.isEmpty)

        // Single-note archive + unarchive with no remaining attachments prunes empty _archive dirs.
        let solo = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Inbox/Solo.md" }))
        store.archiveNote(solo)
        let archivedSolo = try XCTUnwrap(store.allNotes.first(where: { $0.id == "_archive/Inbox/Solo.md" }))
        store.unarchiveNote(archivedSolo)
        XCTAssertTrue(store.archivedRootFolders.isEmpty)
    }

    func testRestoreDeletedNoteProvidesRetryActionThroughSaveFlushBoundary() throws {
        try writeNote("Inbox/Keep.md", content: "# Keep\n")
        try writeNote("Inbox/DeleteMe.md", content: "# DeleteMe\n")

        var flushCount = 0
        let store = makeStore(flushEditor: { completion in
            flushCount += 1
            completion(true)
        })
        let note = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Inbox/DeleteMe.md" }))
        store.deleteNote(note)
        let undo = try XCTUnwrap(store.toast?.undoAction)

        // Lock Inbox so moving the trashed note back fails.
        let inboxDir = vaultRoot.appendingPathComponent("Inbox")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: inboxDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: inboxDir.path)
        }

        let flushesBeforeUndo = flushCount
        undo()
        XCTAssertEqual(flushCount, flushesBeforeUndo + 1)
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Inbox/DeleteMe.md")))
        let retry = try XCTUnwrap(store.errorBanner?.retryAction)

        // Restore write permission and retry through the save-flush boundary.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: inboxDir.path)
        retry()
        XCTAssertEqual(flushCount, flushesBeforeUndo + 2)
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Inbox/DeleteMe.md")))
        XCTAssertEqual(store.selectedNoteID, "Inbox/DeleteMe.md")
    }

    func testCreateFolderFlushesEditsIndexesEmptyFolderAndAcceptsDroppedNotes() throws {
        try writeNote("Projects/Alpha/Spec.md", content: "# Spec\n")
        try writeNote("Inbox/Draft.md", content: "# Draft\n")

        let store = makeStore()
        store.useThreePaneLayout = true
        store.selectedFolderPath = "Projects/Alpha"
        let spec = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Alpha/Spec.md" }))
        store.selectNote(spec)
        store.updateEditorText("# Spec\nUnsaved edit before mkdir\n")
        let generationBefore = store.editorLoadGeneration

        store.createFolder(named: "  Research  ", inside: "Projects/Alpha")

        // Pending edit flushed and empty subfolder created + indexed + selected in 3-pane mode without reloading the open editor.
        XCTAssertEqual(
            try String(contentsOf: vaultRoot.appendingPathComponent("Projects/Alpha/Spec.md"), encoding: .utf8),
            "# Spec\nUnsaved edit before mkdir\n"
        )
        XCTAssertTrue(FolderMover.isRealDirectory(at: vaultRoot.appendingPathComponent("Projects/Alpha/Research")))
        XCTAssertEqual(store.selectedNoteID, "Projects/Alpha/Spec.md")
        XCTAssertEqual(store.editorLoadGeneration, generationBefore)
        XCTAssertEqual(store.selectedFolderPath, "Projects/Alpha/Research")
        XCTAssertTrue(store.expandedFolders.contains("Projects"))
        XCTAssertTrue(store.expandedFolders.contains("Projects/Alpha"))
        XCTAssertNil(store.errorBanner)

        // Empty subfolder survives reloadVault and can accept a dropped note.
        store.reloadVault()
        XCTAssertEqual(store.selectedFolderPath, "Projects/Alpha/Research")
        let draft = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Inbox/Draft.md" }))
        XCTAssertTrue(store.handleNoteDrop([store.makeDragItem(for: draft)], onto: .folder("Projects/Alpha/Research")))
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Alpha/Research/Draft.md")))

        // In 2-pane mode, creating a subfolder expands its parent without changing selectedFolderPath.
        store.useThreePaneLayout = false
        store.selectedFolderPath = nil
        store.expandedFolders = []
        store.createFolder(named: "Notes", inside: "Projects/Alpha/Research")
        XCTAssertTrue(FolderMover.isRealDirectory(at: vaultRoot.appendingPathComponent("Projects/Alpha/Research/Notes")))
        XCTAssertTrue(store.expandedFolders.contains("Projects/Alpha/Research"))
        XCTAssertNil(store.selectedFolderPath)
    }

    func testEmptyActiveDirectoryIndexingExcludesHiddenSymlinksPackagesAndBareArchive() throws {
        try writeNote("Projects/Note.md", content: "# Note\n")
        try FileManager.default.createDirectory(at: vaultRoot.appendingPathComponent("EmptyTop"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vaultRoot.appendingPathComponent("Assets"), withIntermediateDirectories: true)
        try Data("png".utf8).write(to: vaultRoot.appendingPathComponent("Assets/pic.png"))
        try FileManager.default.createDirectory(at: vaultRoot.appendingPathComponent("Projects/_archive"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vaultRoot.appendingPathComponent("_Archive/Empty"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vaultRoot.appendingPathComponent(".hidden"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vaultRoot.appendingPathComponent("Projects/.secret"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vaultRoot.appendingPathComponent("Pkg.bundle"), withIntermediateDirectories: true)
        let outside = tempRoot.appendingPathComponent("outside-dir")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: vaultRoot.appendingPathComponent("LinkedDir"),
            withDestinationURL: outside
        )

        let store = makeStore()
        let rootIDs = store.rootFolders.map(\.id)
        XCTAssertEqual(rootIDs, ["Assets", "EmptyTop", "Projects"])
        let projects = try XCTUnwrap(store.rootFolders.first(where: { $0.id == "Projects" }))
        XCTAssertEqual(projects.subfolders.map(\.id), ["Projects/_archive"])
    }

    func testCreateFolderValidatesNamesCollisionsPackagesAndParents() throws {
        try writeNote("Projects/Existing.md", content: "# Existing\n")
        try FileManager.default.createDirectory(at: vaultRoot.appendingPathComponent("Projects/Sub"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vaultRoot.appendingPathComponent("_archive/Old"), withIntermediateDirectories: true)
        let outside = tempRoot.appendingPathComponent("outside-parent")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: vaultRoot.appendingPathComponent("LinkedParent"),
            withDestinationURL: outside
        )

        let store = makeStore()

        // Blank name is a silent no-op.
        store.createFolder(named: "   ", inside: "Projects")
        XCTAssertNil(store.errorBanner)

        // Invalid single-component names set errorBanner and create nothing.
        for badName in [".", "..", ".hidden", "a/b", "a\\b", ".git"] {
            store.errorBanner = nil
            store.createFolder(named: badName, inside: "Projects")
            XCTAssertNotNil(store.errorBanner, "Expected error for invalid name: \(badName)")
        }

        // macOS package-like name is rejected and not left behind on disk.
        store.errorBanner = nil
        store.createFolder(named: "Trip.bundle", inside: "Projects")
        XCTAssertNotNil(store.errorBanner)
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Trip.bundle")))

        // Case-insensitive collision with existing directory or file is rejected.
        store.errorBanner = nil
        store.createFolder(named: "sub", inside: "Projects")
        XCTAssertNotNil(store.errorBanner)

        store.errorBanner = nil
        store.createFolder(named: "existing.md", inside: "Projects")
        XCTAssertNotNil(store.errorBanner)

        // Archived, hidden, missing, or symlinked parents are rejected.
        try writeNote("Projects/.drafts/Note.md", content: "# Draft\n")
        store.reloadVault()
        for badParent in ["_archive/Old", "Projects/.drafts", "DoesNotExist", "LinkedParent"] {
            store.errorBanner = nil
            store.createFolder(named: "Child", inside: badParent)
            XCTAssertNotNil(store.errorBanner, "Expected error for parent: \(badParent)")
        }
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/.drafts/Child")))
        XCTAssertFalse(FolderMover.itemExists(at: outside.appendingPathComponent("Child")))
    }

    func testDeleteSelectedNoteInTwoPaneSelectsAdjacentSiblingAndClearsWhenFolderEmpty() throws {
        try writeNote("Projects/Alpha/A.md", content: "# A\n")
        try writeNote("Projects/Alpha/B.md", content: "# B\n")
        try writeNote("Projects/Alpha/C.md", content: "# C\n")
        let newestElsewhere = try writeNote("Health/Daily.md", content: "# Daily\n")
        // Ensure Health/Daily.md is the newest note in the vault (first in recentNotes).
        let futureDate = Date().addingTimeInterval(120)
        try FileManager.default.setAttributes([.modificationDate: futureDate], ofItemAtPath: newestElsewhere.path)

        let store = makeStore()
        store.useThreePaneLayout = false
        store.sidebarSection = .notes
        store.expandedFolders = ["Projects", "Projects/Alpha"]

        // Deleting B selects next sibling C without expanding Health.
        let noteB = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Alpha/B.md" }))
        store.selectNote(noteB)
        store.deleteNote(noteB)
        XCTAssertEqual(store.selectedNoteID, "Projects/Alpha/C.md")
        XCTAssertEqual(store.expandedFolders, ["Projects", "Projects/Alpha"])

        // Deleting last item C selects previous sibling A without expanding Health.
        let noteC = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Alpha/C.md" }))
        store.deleteNote(noteC)
        XCTAssertEqual(store.selectedNoteID, "Projects/Alpha/A.md")
        XCTAssertEqual(store.expandedFolders, ["Projects", "Projects/Alpha"])

        // Deleting the final remaining note A clears selection instead of jumping to Health/Daily.md.
        let noteA = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Alpha/A.md" }))
        store.deleteNote(noteA)
        XCTAssertNil(store.selectedNoteID)
        XCTAssertEqual(store.editorText, "")
        XCTAssertEqual(store.expandedFolders, ["Projects", "Projects/Alpha"])
    }

    func testDeleteNoteInThreePanePreservesSelectedFolderAndDoesNotExpandOtherBranches() throws {
        try writeNote("Projects/Alpha/One.md", content: "# One\n")
        try writeNote("Projects/Alpha/Two.md", content: "# Two\n")
        let newestElsewhere = try writeNote("Health/Newest.md", content: "# Newest\n")
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(120)],
            ofItemAtPath: newestElsewhere.path
        )

        let store = makeStore()
        store.useThreePaneLayout = true
        store.sidebarSection = .notes
        store.noteListSortOrder = .titleAscending
        store.expandedFolders = ["Projects"]
        store.selectedFolderPath = "Projects/Alpha"

        let one = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Alpha/One.md" }))
        store.selectNote(one)
        store.expandedFolders = ["Projects"]

        // Deleting One stays in Projects/Alpha and selects Two without expanding Health.
        store.deleteNote(one)
        XCTAssertEqual(store.selectedFolderPath, "Projects/Alpha")
        XCTAssertEqual(store.selectedNoteID, "Projects/Alpha/Two.md")
        XCTAssertEqual(store.expandedFolders, ["Projects"])

        // Deleting the last note in Projects/Alpha keeps Projects/Alpha selected and clears selection.
        let two = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Alpha/Two.md" }))
        store.deleteNote(two)
        XCTAssertEqual(store.selectedFolderPath, "Projects/Alpha")
        XCTAssertNil(store.selectedNoteID)
        XCTAssertEqual(store.expandedFolders, ["Projects"])

        // In 3-pane All Notes view, deleting a note selects the next visible note without expanding its folder.
        try writeNote("Work/ItemA.md", content: "# ItemA\n")
        try writeNote("Work/ItemB.md", content: "# ItemB\n")
        store.reloadVault()
        store.selectedFolderPath = nil
        store.expandedFolders = []
        let itemA = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Work/ItemA.md" }))
        store.selectNote(itemA, expandAncestors: false)
        store.deleteNote(itemA)
        XCTAssertEqual(store.selectedNoteID, "Work/ItemB.md")
        XCTAssertEqual(store.expandedFolders, [])
    }

    func testDeleteUnselectedNotePreservesSelectionIncludingNilAndTreeState() throws {
        try writeNote("Projects/Keep.md", content: "# Keep\n")
        try writeNote("Projects/Remove.md", content: "# Remove\n")
        try writeNote("Health/Other.md", content: "# Other\n")

        let store = makeStore()
        store.useThreePaneLayout = false
        store.expandedFolders = ["Projects"]
        let keep = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Keep.md" }))
        let remove = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Remove.md" }))
        store.selectNote(keep)
        let genBefore = store.editorLoadGeneration

        store.deleteNote(remove)
        XCTAssertEqual(store.selectedNoteID, "Projects/Keep.md")
        XCTAssertEqual(store.editorLoadGeneration, genBefore)
        XCTAssertEqual(store.expandedFolders, ["Projects"])

        // Deleting an unselected note when no note is selected keeps selection nil.
        store.deleteNote(keep)
        XCTAssertNil(store.selectedNoteID)
        let other = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Health/Other.md" }))
        store.deleteNote(other)
        XCTAssertNil(store.selectedNoteID)
        XCTAssertEqual(store.expandedFolders, ["Projects"])
    }

    func testDeleteInRecentArchiveAndFilteredThreePaneUsesPreFlushVisibleOrder() throws {
        let now = Date()
        let noteA = try writeNote("Work/A.md", content: "# A\n")
        let noteB = try writeNote("Personal/B.md", content: "# B\n")
        let noteC = try writeNote("Inbox/C.md", content: "# C\n")
        // Use past timestamps ordered A > B > C so saving B jumps it to the top (B, A, C) if not snapshotted before flush.
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-100)], ofItemAtPath: noteA.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-200)], ofItemAtPath: noteB.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-300)], ofItemAtPath: noteC.path)

        let store = makeStore()
        store.useThreePaneLayout = false
        store.sidebarSection = .recent
        store.expandedFolders = []

        // Edit middle Recent note B and delete immediately: pre-flush order is A, B, C so C is chosen (not A).
        let itemB = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Personal/B.md" }))
        store.selectNote(itemB, expandAncestors: false)
        store.updateEditorText("# B\nEdited right before delete\n")
        store.deleteNote(itemB)
        XCTAssertEqual(store.selectedNoteID, "Inbox/C.md")
        XCTAssertEqual(store.expandedFolders, [])

        // Archive section (3-pane): next sibling, then deleting last note retains selectedFolderPath instead of jumping to Archive root.
        try writeNote("_archive/Old/Alpha.md", content: "# Alpha\n")
        try writeNote("_archive/Old/Beta.md", content: "# Beta\n")
        try writeNote("_archive/Other/Gamma.md", content: "# Gamma\n")
        store.reloadVault()
        store.useThreePaneLayout = true
        store.sidebarSection = .archive
        store.noteListSortOrder = .titleAscending
        store.expandedFolders = ["_archive/Old"]
        store.selectedFolderPath = "_archive/Old"
        let alpha = try XCTUnwrap(store.allNotes.first(where: { $0.id == "_archive/Old/Alpha.md" }))
        store.selectNote(alpha, expandAncestors: false)
        store.deleteNote(alpha)
        XCTAssertEqual(store.selectedNoteID, "_archive/Old/Beta.md")
        XCTAssertEqual(store.selectedFolderPath, "_archive/Old")
        XCTAssertEqual(store.expandedFolders, ["_archive/Old"])
        let beta = try XCTUnwrap(store.allNotes.first(where: { $0.id == "_archive/Old/Beta.md" }))
        store.deleteNote(beta)
        XCTAssertNil(store.selectedNoteID)
        XCTAssertEqual(store.selectedFolderPath, "_archive/Old")
        XCTAssertEqual(store.expandedFolders, ["_archive/Old"])

        // Filtered 3-pane list: filter matches A and C (hides Middle), deleting A selects C then clears.
        try writeNote("FilterDir/A Match.md", content: "# A\n")
        try writeNote("FilterDir/B Hidden.md", content: "# B\n")
        try writeNote("FilterDir/C Match.md", content: "# C\n")
        store.reloadVault()
        store.useThreePaneLayout = true
        store.sidebarSection = .notes
        store.noteListSortOrder = .titleAscending
        store.selectedFolderPath = "FilterDir"
        store.noteListFilterText = "Match"
        let matchA = try XCTUnwrap(store.allNotes.first(where: { $0.id == "FilterDir/A Match.md" }))
        store.selectNote(matchA)
        store.deleteNote(matchA)
        XCTAssertEqual(store.selectedNoteID, "FilterDir/C Match.md")
        let matchC = try XCTUnwrap(store.allNotes.first(where: { $0.id == "FilterDir/C Match.md" }))
        store.deleteNote(matchC)
        XCTAssertNil(store.selectedNoteID)
        XCTAssertEqual(store.selectedFolderPath, "FilterDir")
    }

    func testDeleteNoteRetryRefreshesReplacementSnapshotWhenSelectionChanges() throws {
        try writeNote("Projects/A.md", content: "# A\n")
        try writeNote("Projects/B.md", content: "# B\n")
        try writeNote("Projects/C.md", content: "# C\n")

        var shouldSucceedFlush = false
        let store = makeStore(flushEditor: { completion in
            completion(shouldSucceedFlush)
        })
        store.useThreePaneLayout = false
        store.sidebarSection = .notes

        let noteA = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/A.md" }))
        let noteB = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/B.md" }))
        store.selectNote(noteA)

        // Attempt deleting unselected note B while flush fails; initial pre-flush snapshot is nil.
        store.deleteNote(noteB)
        let retry = try XCTUnwrap(store.errorBanner?.retryAction)

        // User selects B before clicking Retry; Retry must refresh the snapshot and pick sibling C.
        store.selectNote(noteB)
        shouldSucceedFlush = true
        retry()
        XCTAssertEqual(store.selectedNoteID, "Projects/C.md")
    }

    func testFolderBreadcrumbsBuildAccuratePathsForActiveArchivedAndNestedArchiveNames() throws {
        try writeNote("Loose.md", content: "# Loose\n")
        try writeNote("Projects/Alpha/Sub/Spec.md", content: "# Spec\n")
        try writeNote("Projects/_archive/Keep.md", content: "# Keep\n")
        try writeNote("_archive/ArchivedLoose.md", content: "# ArchivedLoose\n")
        try writeNote("_archive/Work/Q1/Report.md", content: "# Report\n")

        let store = makeStore()

        let loose = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Loose.md" }))
        XCTAssertEqual(loose.folderBreadcrumbs, [])

        let nested = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Alpha/Sub/Spec.md" }))
        XCTAssertEqual(nested.folderBreadcrumbs, [
            FolderBreadcrumb(id: "Projects", name: "Projects"),
            FolderBreadcrumb(id: "Projects/Alpha", name: "Alpha"),
            FolderBreadcrumb(id: "Projects/Alpha/Sub", name: "Sub")
        ])

        let nestedArchiveNamed = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/_archive/Keep.md" }))
        XCTAssertFalse(nestedArchiveNamed.isArchived)
        XCTAssertEqual(nestedArchiveNamed.folderBreadcrumbs, [
            FolderBreadcrumb(id: "Projects", name: "Projects"),
            FolderBreadcrumb(id: "Projects/_archive", name: "_archive")
        ])

        let archivedLoose = try XCTUnwrap(store.allNotes.first(where: { $0.id == "_archive/ArchivedLoose.md" }))
        XCTAssertTrue(archivedLoose.isArchived)
        XCTAssertEqual(archivedLoose.folderBreadcrumbs, [])

        let archivedNested = try XCTUnwrap(store.allNotes.first(where: { $0.id == "_archive/Work/Q1/Report.md" }))
        XCTAssertTrue(archivedNested.isArchived)
        XCTAssertEqual(archivedNested.folderBreadcrumbs, [
            FolderBreadcrumb(id: "_archive/Work", name: "Work"),
            FolderBreadcrumb(id: "_archive/Work/Q1", name: "Q1")
        ])
    }

    func testJumpToFolderAndArchiveRevealSidebarExpandAncestorsAndRequestScroll() throws {
        try writeNote("Projects/Alpha/Sub/Spec.md", content: "# Spec\n")
        try writeNote("_archive/Work/Q1/Report.md", content: "# Report\n")

        let store = makeStore()
        let spec = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Alpha/Sub/Spec.md" }))
        store.selectNote(spec)
        let genBefore = store.editorLoadGeneration

        // Jumping from Recent with hidden sidebar reveals sidebar, switches to Notes, expands target, and emits scroll request.
        store.showSidebar = false
        store.useThreePaneLayout = true
        store.sidebarSection = .recent
        store.expandedFolders = []
        store.jumpToFolder("Projects/Alpha")

        XCTAssertTrue(store.showSidebar)
        XCTAssertEqual(store.sidebarSection, .notes)
        XCTAssertEqual(store.selectedFolderPath, "Projects/Alpha")
        XCTAssertTrue(store.expandedFolders.contains("Projects"))
        XCTAssertTrue(store.expandedFolders.contains("Projects/Alpha"))
        XCTAssertEqual(store.selectedNoteID, "Projects/Alpha/Sub/Spec.md")
        XCTAssertEqual(store.editorLoadGeneration, genBefore)

        let firstRequest = try XCTUnwrap(store.sidebarScrollRequest)
        XCTAssertEqual(firstRequest.folderID, "Projects/Alpha")
        XCTAssertEqual(firstRequest.rootFolderID, "Projects")

        // Re-clicking the same breadcrumb generates a fresh request ID so scroll re-triggers.
        store.jumpToFolder("Projects/Alpha")
        let secondRequest = try XCTUnwrap(store.sidebarScrollRequest)
        XCTAssertNotEqual(secondRequest.id, firstRequest.id)
        store.consumeSidebarScrollRequest(firstRequest.id)
        XCTAssertEqual(store.sidebarScrollRequest?.id, secondRequest.id)
        store.consumeSidebarScrollRequest(secondRequest.id)
        XCTAssertNil(store.sidebarScrollRequest)

        // Jumping to an archived folder switches to Archive and sets rootFolderID properly.
        store.jumpToFolder("_archive/Work/Q1")
        XCTAssertEqual(store.sidebarSection, .archive)
        XCTAssertEqual(store.selectedFolderPath, "_archive/Work/Q1")
        XCTAssertTrue(store.expandedFolders.contains("_archive/Work"))
        XCTAssertTrue(store.expandedFolders.contains("_archive/Work/Q1"))
        XCTAssertEqual(store.sidebarScrollRequest?.rootFolderID, "_archive/Work")

        // Jumping to Archive badge clears selectedFolderPath and keeps sidebar visible in Archive.
        store.showSidebar = false
        store.jumpToArchiveSection()
        XCTAssertTrue(store.showSidebar)
        XCTAssertEqual(store.sidebarSection, .archive)
        XCTAssertNil(store.selectedFolderPath)
        XCTAssertNil(store.sidebarScrollRequest)

        // In 2-pane mode, jumping expands and requests scroll without mutating 3-pane selectedFolderPath.
        store.useThreePaneLayout = false
        store.selectedFolderPath = "Other"
        store.expandedFolders = []
        store.jumpToFolder("Projects/Alpha")
        XCTAssertEqual(store.sidebarSection, .notes)
        XCTAssertTrue(store.expandedFolders.contains("Projects/Alpha"))
        XCTAssertEqual(store.selectedFolderPath, "Other")
        XCTAssertEqual(store.sidebarScrollRequest?.folderID, "Projects/Alpha")
    }
}
