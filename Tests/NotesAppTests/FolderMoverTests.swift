import XCTest
@testable import NotesApp

final class FolderMoverTests: XCTestCase {
    private var tempRoot: URL!
    private var vaultRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("slate-folder-mover-tests-\(UUID().uuidString)")
        vaultRoot = tempRoot.appendingPathComponent("vault")
        try FileManager.default.createDirectory(at: vaultRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    @discardableResult
    private func writeFile(_ relPath: String, content: String = "# Note\n") throws -> URL {
        let url = vaultRoot.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testUniqueURLHandlesDottedFoldersAndExtensionlessFiles() throws {
        let dottedDir = vaultRoot.appendingPathComponent("v1.2")
        try FileManager.default.createDirectory(at: dottedDir, withIntermediateDirectories: true)
        XCTAssertEqual(FolderMover.uniqueURL(for: dottedDir, isDirectory: true).lastPathComponent, "v1.2 2")

        let extensionlessFile = try writeFile("README", content: "hello")
        XCTAssertEqual(FolderMover.uniqueURL(for: extensionlessFile, isDirectory: false).lastPathComponent, "README 2")

        let mdFile = try writeFile("Guide.md", content: "# Guide\n")
        XCTAssertEqual(FolderMover.uniqueURL(for: mdFile, isDirectory: false).lastPathComponent, "Guide 2.md")
    }

    func testFirstArchiveInFreshVaultCreatesArchiveParentAndReversesCleanly() throws {
        try writeFile("Projects/Alpha/Spec.md", content: "# Spec\n")
        try writeFile("Projects/Alpha/assets/diagram.png", content: "png-bytes")

        let src = vaultRoot.appendingPathComponent("Projects/Alpha")
        let dst = vaultRoot.appendingPathComponent("_archive/Projects/Alpha")

        let ledger = try FolderMover.mergeMove(from: src, to: dst, inside: vaultRoot)

        XCTAssertFalse(FolderMover.itemExists(at: src))
        XCTAssertTrue(FolderMover.itemExists(at: dst.appendingPathComponent("Spec.md")))
        XCTAssertTrue(FolderMover.itemExists(at: dst.appendingPathComponent("assets/diagram.png")))
        XCTAssertEqual(ledger.createdDirectories.count, 2) // _archive and _archive/Projects

        let result = try FolderMover.reverse(ledger, inside: vaultRoot)
        XCTAssertEqual(result.restoredCount, 1)
        XCTAssertEqual(result.skippedMissingCount, 0)
        XCTAssertTrue(FolderMover.itemExists(at: src.appendingPathComponent("Spec.md")))
        XCTAssertTrue(FolderMover.itemExists(at: src.appendingPathComponent("assets/diagram.png")))
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive")))
    }

    func testMergeWhenArchiveFolderAlreadyExistsPreservesPriorNotesAndReversesOnlyNewOnes() throws {
        try writeFile("_archive/Projects/Alpha/Old.md", content: "# Old\n")
        try writeFile("_archive/Projects/Alpha/Same.md", content: "# Archived Same\n")
        try writeFile("Projects/Alpha/New.md", content: "# New\n")
        try writeFile("Projects/Alpha/Same.md", content: "# Active Same\n")
        let emptySub = vaultRoot.appendingPathComponent("Projects/Alpha/EmptySub")
        let existingEmptySub = vaultRoot.appendingPathComponent("_archive/Projects/Alpha/EmptySub")
        try FileManager.default.createDirectory(at: emptySub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: existingEmptySub, withIntermediateDirectories: true)

        let src = vaultRoot.appendingPathComponent("Projects/Alpha")
        let dst = vaultRoot.appendingPathComponent("_archive/Projects/Alpha")

        let ledger = try FolderMover.mergeMove(from: src, to: dst, inside: vaultRoot)

        XCTAssertFalse(FolderMover.itemExists(at: src))
        XCTAssertEqual(try String(contentsOf: dst.appendingPathComponent("Old.md"), encoding: .utf8), "# Old\n")
        XCTAssertEqual(try String(contentsOf: dst.appendingPathComponent("Same.md"), encoding: .utf8), "# Archived Same\n")
        XCTAssertEqual(try String(contentsOf: dst.appendingPathComponent("Same 2.md"), encoding: .utf8), "# Active Same\n")
        XCTAssertEqual(try String(contentsOf: dst.appendingPathComponent("New.md"), encoding: .utf8), "# New\n")

        _ = try FolderMover.reverse(ledger, inside: vaultRoot)

        // Prior archived notes remain archived; newly archived notes and empty subfolder return to original paths.
        XCTAssertTrue(FolderMover.itemExists(at: dst.appendingPathComponent("Old.md")))
        XCTAssertTrue(FolderMover.itemExists(at: dst.appendingPathComponent("Same.md")))
        XCTAssertFalse(FolderMover.itemExists(at: dst.appendingPathComponent("New.md")))
        XCTAssertFalse(FolderMover.itemExists(at: dst.appendingPathComponent("Same 2.md")))
        XCTAssertEqual(try String(contentsOf: src.appendingPathComponent("Same.md"), encoding: .utf8), "# Active Same\n")
        XCTAssertEqual(try String(contentsOf: src.appendingPathComponent("New.md"), encoding: .utf8), "# New\n")
        XCTAssertTrue(FolderMover.isRealDirectory(at: emptySub))
    }

    func testMergeRejectsConflictingNonMarkdownAttachmentWithoutMutating() throws {
        try writeFile("_archive/Projects/Alpha/diagram.png", content: "old-image")
        try writeFile("Projects/Alpha/Spec.md", content: "![](diagram.png)\n")
        try writeFile("Projects/Alpha/diagram.png", content: "new-image")

        let src = vaultRoot.appendingPathComponent("Projects/Alpha")
        let dst = vaultRoot.appendingPathComponent("_archive/Projects/Alpha")

        XCTAssertThrowsError(try FolderMover.mergeMove(from: src, to: dst, inside: vaultRoot)) { error in
            XCTAssertEqual(error as? FolderMoveError, .conflictingAttachment("_archive/Projects/Alpha/diagram.png"))
        }

        // Source remains completely untouched and archive image unchanged.
        XCTAssertTrue(FolderMover.itemExists(at: src.appendingPathComponent("Spec.md")))
        XCTAssertEqual(try String(contentsOf: src.appendingPathComponent("diagram.png"), encoding: .utf8), "new-image")
        XCTAssertEqual(try String(contentsOf: dst.appendingPathComponent("diagram.png"), encoding: .utf8), "old-image")
    }

    func testMergeMovesChildSymlinkAsLinkWithoutFollowing() throws {
        let outsideDir = tempRoot.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        let outsideSecret = outsideDir.appendingPathComponent("secret.txt")
        try "keep".write(to: outsideSecret, atomically: true, encoding: .utf8)

        try writeFile("Projects/Alpha/Note.md", content: "# Note\n")
        try writeFile("_archive/Projects/Alpha/Existing.md", content: "# Existing\n")
        let linkURL = vaultRoot.appendingPathComponent("Projects/Alpha/ext-link")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: outsideDir)

        let src = vaultRoot.appendingPathComponent("Projects/Alpha")
        let dst = vaultRoot.appendingPathComponent("_archive/Projects/Alpha")

        let ledger = try FolderMover.mergeMove(from: src, to: dst, inside: vaultRoot)

        let movedLink = dst.appendingPathComponent("ext-link")
        XCTAssertTrue(FolderMover.isSymbolicLink(at: movedLink))
        XCTAssertTrue(FolderMover.itemExists(at: outsideSecret))

        _ = try FolderMover.reverse(ledger, inside: vaultRoot)
        XCTAssertTrue(FolderMover.isSymbolicLink(at: linkURL))
        XCTAssertFalse(FolderMover.itemExists(at: movedLink))
    }

    func testValidationRejectsUnsafePathsAndSymlinkedArchiveRoot() throws {
        try writeFile("Projects/Note.md")

        XCTAssertThrowsError(try FolderMover.validateFolderPath("", in: vaultRoot))
        XCTAssertThrowsError(try FolderMover.validateFolderPath("_archive", in: vaultRoot))
        XCTAssertThrowsError(try FolderMover.validateFolderPath(".git", in: vaultRoot))
        XCTAssertThrowsError(try FolderMover.validateFolderPath("../escape", in: vaultRoot))
        XCTAssertThrowsError(try FolderMover.validateFolderPath("_archive/Projects", in: vaultRoot, expectingArchived: false))
        XCTAssertThrowsError(try FolderMover.validateFolderPath("Projects", in: vaultRoot, expectingArchived: true))

        // Symlinked _archive root pointing outside the vault must be rejected on destination validation.
        let outsideArchive = tempRoot.appendingPathComponent("external-archive")
        try FileManager.default.createDirectory(at: outsideArchive, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: vaultRoot.appendingPathComponent("_archive"),
            withDestinationURL: outsideArchive
        )

        let src = vaultRoot.appendingPathComponent("Projects")
        let dst = vaultRoot.appendingPathComponent("_archive/Projects")
        XCTAssertThrowsError(try FolderMover.mergeMove(from: src, to: dst, inside: vaultRoot)) { error in
            XCTAssertEqual(error as? FolderMoveError, .unsafeSymlinkAncestor("_archive"))
        }
        XCTAssertTrue(FolderMover.itemExists(at: src.appendingPathComponent("Note.md")))
    }

    func testReverseMergesWhenOriginalFolderWasRecreatedBeforeUndo() throws {
        try writeFile("Projects/Alpha/Original.md", content: "# Original\n")
        let src = vaultRoot.appendingPathComponent("Projects/Alpha")
        let dst = vaultRoot.appendingPathComponent("_archive/Projects/Alpha")

        let ledger = try FolderMover.mergeMove(from: src, to: dst, inside: vaultRoot)

        // User creates both a new note and a colliding note in Projects/Alpha before clicking Undo.
        try writeFile("Projects/Alpha/Fresh.md", content: "# Fresh\n")
        try writeFile("Projects/Alpha/Original.md", content: "# Recreated\n")

        let result = try FolderMover.reverse(ledger, inside: vaultRoot)
        XCTAssertEqual(result.restoredCount, 1)
        XCTAssertEqual(result.renamedConflictCount, 1)
        XCTAssertEqual(try String(contentsOf: src.appendingPathComponent("Original.md"), encoding: .utf8), "# Recreated\n")
        XCTAssertEqual(try String(contentsOf: src.appendingPathComponent("Original 2.md"), encoding: .utf8), "# Original\n")
        XCTAssertTrue(FolderMover.itemExists(at: src.appendingPathComponent("Fresh.md")))
        XCTAssertFalse(FolderMover.itemExists(at: dst))
    }

    func testMergeRollbackRestoresMovedEntriesOnMidMergeFailure() throws {
        try writeFile("_archive/Projects/Alpha/Existing.md", content: "# Existing\n")
        try writeFile("_archive/Projects/Alpha/z-locked/Keep.md", content: "# Keep\n")
        try writeFile("Projects/Alpha/a-first.md", content: "# First\n")
        try writeFile("Projects/Alpha/z-locked/New.md", content: "# New\n")

        let lockedDst = vaultRoot.appendingPathComponent("_archive/Projects/Alpha/z-locked")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lockedDst.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDst.path)
        }

        let src = vaultRoot.appendingPathComponent("Projects/Alpha")
        let dst = vaultRoot.appendingPathComponent("_archive/Projects/Alpha")

        XCTAssertThrowsError(try FolderMover.mergeMove(from: src, to: dst, inside: vaultRoot))

        // First file moved before failure must be rolled back to src.
        XCTAssertTrue(FolderMover.itemExists(at: src.appendingPathComponent("a-first.md")))
        XCTAssertTrue(FolderMover.itemExists(at: src.appendingPathComponent("z-locked/New.md")))
        XCTAssertFalse(FolderMover.itemExists(at: dst.appendingPathComponent("a-first.md")))
    }

    func testReverseRenamesCollidingMarkdownAndRejectsRecreatedFileAtRemovedSubdir() throws {
        try writeFile("_archive/Projects/Alpha/Existing.md", content: "# Existing\n")
        try writeFile("Projects/Alpha/Note.md", content: "# Original\n")
        try writeFile("Projects/Alpha/Sub/Deep.md", content: "# Deep\n")
        let existingSub = vaultRoot.appendingPathComponent("_archive/Projects/Alpha/Sub")
        try FileManager.default.createDirectory(at: existingSub, withIntermediateDirectories: true)

        let src = vaultRoot.appendingPathComponent("Projects/Alpha")
        let dst = vaultRoot.appendingPathComponent("_archive/Projects/Alpha")
        let ledger = try FolderMover.mergeMove(from: src, to: dst, inside: vaultRoot)

        // Recreate Sub as a regular file -> reverse must reject before moving anything.
        try writeFile("Projects/Alpha/Sub", content: "blocking file")
        XCTAssertThrowsError(try FolderMover.reverse(ledger, inside: vaultRoot)) { error in
            XCTAssertEqual(error as? FolderMoveError, .undoConflict("Projects/Alpha/Sub"))
        }
        XCTAssertTrue(FolderMover.itemExists(at: dst.appendingPathComponent("Note.md")))

        // Remove blocking file and instead recreate Note.md -> reverse renames restored Note.md to Note 2.md.
        try FileManager.default.removeItem(at: vaultRoot.appendingPathComponent("Projects/Alpha/Sub"))
        try writeFile("Projects/Alpha/Note.md", content: "# Recreated\n")

        let result = try FolderMover.reverse(ledger, inside: vaultRoot)
        XCTAssertEqual(result.renamedConflictCount, 1)
        XCTAssertEqual(try String(contentsOf: src.appendingPathComponent("Note.md"), encoding: .utf8), "# Recreated\n")
        XCTAssertEqual(try String(contentsOf: src.appendingPathComponent("Note 2.md"), encoding: .utf8), "# Original\n")
        XCTAssertTrue(FolderMover.itemExists(at: src.appendingPathComponent("Sub/Deep.md")))
    }

    func testSymlinkedVaultRootWorksForMergeMoveAndRestoreDirectory() throws {
        let symlinkVault = tempRoot.appendingPathComponent("vault-symlink")
        try FileManager.default.createSymbolicLink(at: symlinkVault, withDestinationURL: vaultRoot)
        try writeFile("Projects/Alpha/Spec.md", content: "# Spec\n")

        let src = symlinkVault.appendingPathComponent("Projects/Alpha")
        let dst = symlinkVault.appendingPathComponent("_archive/Projects/Alpha")

        let ledger = try FolderMover.mergeMove(from: src, to: dst, inside: symlinkVault)
        XCTAssertTrue(FolderMover.itemExists(at: dst.appendingPathComponent("Spec.md")))
        _ = try FolderMover.reverse(ledger, inside: symlinkVault)
        XCTAssertTrue(FolderMover.itemExists(at: src.appendingPathComponent("Spec.md")))

        let externalTrash = tempRoot.appendingPathComponent("external-trash/Alpha")
        try FileManager.default.createDirectory(at: externalTrash.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: src, to: externalTrash)

        _ = try FolderMover.restoreDirectory(from: externalTrash, to: src, inside: symlinkVault)
        XCTAssertTrue(FolderMover.itemExists(at: src.appendingPathComponent("Spec.md")))
    }

    func testArchiveCaseConflictRejectsDifferentlyCasedArchiveDirectory() throws {
        try FileManager.default.createDirectory(
            at: vaultRoot.appendingPathComponent("_Archive"),
            withIntermediateDirectories: true
        )
        XCTAssertThrowsError(
            try FolderMover.validateFolderPath("_archive/Projects", in: vaultRoot, expectingArchived: true)
        ) { error in
            XCTAssertEqual(error as? FolderMoveError, .archiveCaseConflict("_Archive"))
        }
    }

    func testReverseRollsBackCompletedMovesOnFailureSoRetryPreservesCollisionMapping() throws {
        try writeFile("_archive/Projects/Alpha/Existing.md", content: "# Existing\n")
        try writeFile("_archive/Projects/Alpha/Sub/Keep.md", content: "# Keep\n")
        try writeFile("Projects/Alpha/Sub/A.md", content: "# Original A\n")
        try writeFile("Projects/Alpha/Z.md", content: "# Original Z\n")
        try writeFile("Projects/Alpha/Z 2.md", content: "# Original Z 2\n")

        let src = vaultRoot.appendingPathComponent("Projects/Alpha")
        let dst = vaultRoot.appendingPathComponent("_archive/Projects/Alpha")
        let ledger = try FolderMover.mergeMove(from: src, to: dst, inside: vaultRoot)

        // Recreate both Z.md and Sub/A.md and lock Projects/Alpha/Sub so reversing Z 2.md (unconflicted)
        // and Z.md (conflicted -> Z 3.md) succeed first, then Sub/A.md (conflicted in locked Sub) fails.
        try writeFile("Projects/Alpha/Z.md", content: "# Replacement Z\n")
        try writeFile("Projects/Alpha/Sub/A.md", content: "# Replacement A\n")
        let lockedSub = vaultRoot.appendingPathComponent("Projects/Alpha/Sub")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lockedSub.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedSub.path)
        }

        XCTAssertThrowsError(try FolderMover.reverse(ledger, inside: vaultRoot))

        // Rollback must return both Z 2.md and Z 3.md back to _archive so retry restores and maps them accurately.
        XCTAssertFalse(FolderMover.itemExists(at: src.appendingPathComponent("Z 2.md")))
        XCTAssertFalse(FolderMover.itemExists(at: src.appendingPathComponent("Z 3.md")))
        XCTAssertTrue(FolderMover.itemExists(at: dst.appendingPathComponent("Z.md")))
        XCTAssertTrue(FolderMover.itemExists(at: dst.appendingPathComponent("Z 2.md")))
        XCTAssertEqual(
            try String(contentsOf: src.appendingPathComponent("Z.md"), encoding: .utf8),
            "# Replacement Z\n"
        )

        // Unlock and retry: unconflicted Z 2.md keeps its exact path, conflicted Z.md becomes Z 3.md, and Sub/A.md becomes Sub/A 2.md.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedSub.path)
        let result = try FolderMover.reverse(ledger, inside: vaultRoot)

        XCTAssertEqual(result.renamedConflictCount, 2)
        XCTAssertEqual(
            try String(contentsOf: src.appendingPathComponent("Z 2.md"), encoding: .utf8),
            "# Original Z 2\n"
        )
        XCTAssertEqual(
            try String(contentsOf: src.appendingPathComponent("Z 3.md"), encoding: .utf8),
            "# Original Z\n"
        )
        XCTAssertEqual(
            try String(contentsOf: src.appendingPathComponent("Sub/A 2.md"), encoding: .utf8),
            "# Original A\n"
        )
        let canonicalSrc = vaultRoot.standardizedFileURL.resolvingSymlinksInPath().appendingPathComponent("Projects/Alpha")
        XCTAssertTrue(
            result.restoredEntries.contains(
                .init(
                    from: canonicalSrc.appendingPathComponent("Z.md"),
                    to: canonicalSrc.appendingPathComponent("Z 3.md")
                )
            )
        )
    }

    func testMoveNoteBetweenFoldersVaultRootArchiveAndUndo() throws {
        try writeFile("Projects/Alpha/Spec.md", content: "# Spec\n")

        let move1 = try XCTUnwrap(
            try FolderMover.moveNote(fromRelativePath: "Projects/Alpha/Spec.md", toFolder: "Work/Q1", in: vaultRoot)
        )
        XCTAssertEqual(move1.fromRelativePath, "Projects/Alpha/Spec.md")
        XCTAssertEqual(move1.toRelativePath, "Work/Q1/Spec.md")
        XCTAssertFalse(move1.wasRenamed)
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Alpha/Spec.md")))
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Work/Q1/Spec.md")))

        let undo1 = try FolderMover.undoNoteMove(move1, in: vaultRoot)
        XCTAssertEqual(undo1.restoredRelativePath, "Projects/Alpha/Spec.md")
        XCTAssertFalse(undo1.wasRenamed)
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Alpha/Spec.md")))
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Work")))

        let moveToRoot = try XCTUnwrap(
            try FolderMover.moveNote(fromRelativePath: "Projects/Alpha/Spec.md", toFolder: "", in: vaultRoot)
        )
        XCTAssertEqual(moveToRoot.toRelativePath, "Spec.md")
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Spec.md")))

        let moveToArchive = try XCTUnwrap(
            try FolderMover.moveNote(fromRelativePath: "Spec.md", toFolder: "_archive/Legacy", in: vaultRoot)
        )
        XCTAssertEqual(moveToArchive.toRelativePath, "_archive/Legacy/Spec.md")

        let moveOutOfArchive = try XCTUnwrap(
            try FolderMover.moveNote(fromRelativePath: "_archive/Legacy/Spec.md", toFolder: "Projects/Alpha", in: vaultRoot)
        )
        XCTAssertEqual(moveOutOfArchive.toRelativePath, "Projects/Alpha/Spec.md")
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive/Legacy")))
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive")))
    }

    func testMoveNoteCollisionNeverOverwritesAndUndoCollisionRenamesSafely() throws {
        try writeFile("Inbox/Note.md", content: "# Inbox Note\n")
        try writeFile("Work/Note.md", content: "# Existing Work Note\n")

        let move = try XCTUnwrap(
            try FolderMover.moveNote(fromRelativePath: "Inbox/Note.md", toFolder: "Work", in: vaultRoot)
        )
        XCTAssertEqual(move.toRelativePath, "Work/Note 2.md")
        XCTAssertTrue(move.wasRenamed)
        XCTAssertEqual(try String(contentsOf: vaultRoot.appendingPathComponent("Work/Note.md"), encoding: .utf8), "# Existing Work Note\n")
        XCTAssertEqual(try String(contentsOf: vaultRoot.appendingPathComponent("Work/Note 2.md"), encoding: .utf8), "# Inbox Note\n")

        try writeFile("Inbox/Note.md", content: "# Recreated Inbox Note\n")
        let undo = try FolderMover.undoNoteMove(move, in: vaultRoot)
        XCTAssertEqual(undo.restoredRelativePath, "Inbox/Note 2.md")
        XCTAssertTrue(undo.wasRenamed)
        XCTAssertEqual(try String(contentsOf: vaultRoot.appendingPathComponent("Inbox/Note.md"), encoding: .utf8), "# Recreated Inbox Note\n")
        XCTAssertEqual(try String(contentsOf: vaultRoot.appendingPathComponent("Inbox/Note 2.md"), encoding: .utf8), "# Inbox Note\n")
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Work/Note 2.md")))
    }

    func testMoveNoteSameFolderIsNoOp() throws {
        try writeFile("Projects/Spec.md", content: "# Spec\n")
        try writeFile("RootNote.md", content: "# Root\n")

        XCTAssertNil(try FolderMover.moveNote(fromRelativePath: "Projects/Spec.md", toFolder: "Projects", in: vaultRoot))
        XCTAssertNil(try FolderMover.moveNote(fromRelativePath: "RootNote.md", toFolder: "", in: vaultRoot))
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Spec.md")))
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("RootNote.md")))
    }

    func testMoveNoteValidationRejectsTraversalSymlinksIgnoredAndNonMarkdown() throws {
        try writeFile("Projects/Spec.md", content: "# Spec\n")
        try writeFile("Projects/diagram.png", content: "png")
        try writeFile("Work/BlockingFile", content: "not a dir")

        let outsideDir = tempRoot.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        let outsideNote = outsideDir.appendingPathComponent("Secret.md")
        try "# Secret\n".write(to: outsideNote, atomically: true, encoding: .utf8)

        let symlinkFolder = vaultRoot.appendingPathComponent("SymlinkFolder")
        try FileManager.default.createSymbolicLink(at: symlinkFolder, withDestinationURL: outsideDir)

        let symlinkNote = vaultRoot.appendingPathComponent("Projects/Link.md")
        try FileManager.default.createSymbolicLink(at: symlinkNote, withDestinationURL: outsideNote)

        XCTAssertThrowsError(try FolderMover.moveNote(fromRelativePath: "../outside/Secret.md", toFolder: "Projects", in: vaultRoot))
        XCTAssertThrowsError(try FolderMover.moveNote(fromRelativePath: "Projects/Spec.md", toFolder: "../outside", in: vaultRoot))
        XCTAssertThrowsError(try FolderMover.moveNote(fromRelativePath: "Projects/Spec.md", toFolder: ".git", in: vaultRoot))
        XCTAssertThrowsError(try FolderMover.moveNote(fromRelativePath: "Projects/Spec.md", toFolder: "_archive/.git", in: vaultRoot))
        XCTAssertThrowsError(try FolderMover.moveNote(fromRelativePath: "Projects/diagram.png", toFolder: "Work", in: vaultRoot))
        XCTAssertThrowsError(try FolderMover.moveNote(fromRelativePath: "Projects/Link.md", toFolder: "Work", in: vaultRoot)) { error in
            XCTAssertEqual(error as? FolderMoveError, .unsafeSymlinkAncestor("Projects/Link.md"))
        }
        XCTAssertThrowsError(try FolderMover.moveNote(fromRelativePath: "Projects/Spec.md", toFolder: "SymlinkFolder", in: vaultRoot)) { error in
            XCTAssertEqual(error as? FolderMoveError, .unsafeSymlinkAncestor("SymlinkFolder"))
        }
        XCTAssertThrowsError(try FolderMover.moveNote(fromRelativePath: "Projects/Spec.md", toFolder: "Work/BlockingFile", in: vaultRoot)) { error in
            XCTAssertEqual(error as? FolderMoveError, .typeConflict("Work/BlockingFile"))
        }
    }

    func testUndoNoteMovePreservesPreExistingEmptyArchiveFolder() throws {
        try writeFile("Projects/Spec.md", content: "# Spec\n")
        let preExistingArchiveDir = vaultRoot.appendingPathComponent("_archive/ExistingEmpty")
        try FileManager.default.createDirectory(at: preExistingArchiveDir, withIntermediateDirectories: true)

        let moved = try XCTUnwrap(FolderMover.moveNote(
            fromRelativePath: "Projects/Spec.md",
            toFolder: "_archive/ExistingEmpty",
            in: vaultRoot
        ))
        XCTAssertTrue(moved.createdDirectories.isEmpty)

        _ = try FolderMover.undoNoteMove(moved, in: vaultRoot)

        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Spec.md")))
        XCTAssertTrue(FolderMover.isRealDirectory(at: preExistingArchiveDir))
    }

    func testRenameNoteCaseOnlyCollisionAndValidation() throws {
        try writeFile("Projects/spec.md", content: "# Spec\n")
        try writeFile("Projects/Other.md", content: "# Other\n")

        // Case-only rename on APFS must update exact directory entry casing without colliding.
        let caseRenamed = try XCTUnwrap(FolderMover.renameNote(
            fromRelativePath: "Projects/spec.md",
            toTitle: "Spec",
            in: vaultRoot
        ))
        XCTAssertEqual(caseRenamed.fromRelativePath, "Projects/spec.md")
        XCTAssertEqual(caseRenamed.toRelativePath, "Projects/Spec.md")
        let entries = try FileManager.default.contentsOfDirectory(
            atPath: vaultRoot.appendingPathComponent("Projects").path
        )
        XCTAssertTrue(entries.contains("Spec.md"))
        XCTAssertFalse(entries.contains("spec.md"))

        // Exact same name is a no-op.
        XCTAssertNil(try FolderMover.renameNote(fromRelativePath: "Projects/Spec.md", toTitle: "Spec", in: vaultRoot))

        // Collision rejects without overwriting.
        XCTAssertThrowsError(try FolderMover.renameNote(
            fromRelativePath: "Projects/Spec.md",
            toTitle: "Other",
            in: vaultRoot
        )) { error in
            XCTAssertEqual(error as? FolderMoveError, .destinationExists("Projects/Other.md"))
        }

        // Traversal, hidden names, path separators (including combining-mark slash), and symlinks are rejected.
        XCTAssertThrowsError(try FolderMover.renameNote(fromRelativePath: "Projects/Spec.md", toTitle: "../Escape", in: vaultRoot))
        XCTAssertThrowsError(try FolderMover.renameNote(fromRelativePath: "Projects/Spec.md", toTitle: ".hidden", in: vaultRoot))
        XCTAssertThrowsError(try FolderMover.renameNote(fromRelativePath: "Projects/Spec.md", toTitle: "Sub/Name", in: vaultRoot))
        XCTAssertThrowsError(try FolderMover.renameNote(fromRelativePath: "Projects/Spec.md", toTitle: "Sub/\u{0301}Name", in: vaultRoot))

        // Prefilled stem for `Guide.md.md` is a no-op and literal Undo restores `Guide.md.md`.
        try writeFile("Projects/Guide.md.md", content: "# Guide\n")
        XCTAssertNil(try FolderMover.renameNote(fromRelativePath: "Projects/Guide.md.md", toTitle: "Guide.md", in: vaultRoot))
        let renamedDouble = try XCTUnwrap(FolderMover.renameNote(fromRelativePath: "Projects/Guide.md.md", toTitle: "Guide", in: vaultRoot))
        XCTAssertEqual(renamedDouble.toRelativePath, "Projects/Guide.md")
        try FolderMover.restoreSiblingRename(
            fromRelativePath: renamedDouble.toRelativePath,
            toExactRelativePath: renamedDouble.fromRelativePath,
            isDirectory: false,
            in: vaultRoot
        )
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Guide.md.md")))

        let outside = tempRoot.appendingPathComponent("outside.md")
        try "# Outside\n".write(to: outside, atomically: true, encoding: .utf8)
        let symNote = vaultRoot.appendingPathComponent("Projects/Sym.md")
        try FileManager.default.createSymbolicLink(at: symNote, withDestinationURL: outside)
        XCTAssertThrowsError(try FolderMover.renameNote(fromRelativePath: "Projects/Sym.md", toTitle: "Renamed", in: vaultRoot)) { error in
            XCTAssertEqual(error as? FolderMoveError, .unsafeSymlinkAncestor("Projects/Sym.md"))
        }
    }

    func testRenameFolderCaseOnlyCollisionArchiveAndDotValidation() throws {
        try writeFile("projects/Alpha.md", content: "# Alpha\n")
        try writeFile("Work/Beta.md", content: "# Beta\n")
        try writeFile("_archive/Old/Gamma.md", content: "# Gamma\n")
        try writeFile(".secret/Note.md", content: "# Secret\n")

        // Case-only rename on APFS
        let caseRenamed = try XCTUnwrap(FolderMover.renameFolder(
            fromRelativePath: "projects",
            toName: "Projects",
            in: vaultRoot
        ))
        XCTAssertEqual(caseRenamed.fromRelativePath, "projects")
        XCTAssertEqual(caseRenamed.toRelativePath, "Projects")
        let rootEntries = try FileManager.default.contentsOfDirectory(atPath: vaultRoot.path)
        XCTAssertTrue(rootEntries.contains("Projects"))
        XCTAssertFalse(rootEntries.contains("projects"))

        // Archived folder rename preserves `_archive/` parent
        let archiveRenamed = try XCTUnwrap(FolderMover.renameFolder(
            fromRelativePath: "_archive/Old",
            toName: "Legacy",
            in: vaultRoot
        ))
        XCTAssertEqual(archiveRenamed.toRelativePath, "_archive/Legacy")
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive/Legacy/Gamma.md")))

        // Collision, vault-root reserved `_archive`, package names, and dot-folder source & target are rejected
        XCTAssertThrowsError(try FolderMover.renameFolder(fromRelativePath: "Projects", toName: "Work", in: vaultRoot)) { error in
            XCTAssertEqual(error as? FolderMoveError, .destinationExists("Work"))
        }
        XCTAssertThrowsError(try FolderMover.renameFolder(fromRelativePath: "Projects", toName: "_archive", in: vaultRoot))
        XCTAssertThrowsError(try FolderMover.renameFolder(fromRelativePath: "Projects", toName: "Projects.bundle", in: vaultRoot))
        XCTAssertTrue(FolderMover.isRealDirectory(at: vaultRoot.appendingPathComponent("Projects")))
        XCTAssertThrowsError(try FolderMover.renameFolder(fromRelativePath: "Projects", toName: ".hidden", in: vaultRoot))
        XCTAssertThrowsError(try FolderMover.renameFolder(fromRelativePath: ".secret", toName: "Visible", in: vaultRoot))

        // Nested `_archive` folder rename and Undo succeed.
        try writeFile("Projects/_archive/Nested.md", content: "# Nested\n")
        let nestedRenamed = try XCTUnwrap(FolderMover.renameFolder(
            fromRelativePath: "Projects/_archive",
            toName: "OldSub",
            in: vaultRoot
        ))
        XCTAssertEqual(nestedRenamed.toRelativePath, "Projects/OldSub")
        try FolderMover.restoreSiblingRename(
            fromRelativePath: nestedRenamed.toRelativePath,
            toExactRelativePath: nestedRenamed.fromRelativePath,
            isDirectory: true,
            in: vaultRoot
        )
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/_archive/Nested.md")))
    }

    func testDuplicateNoteAndFolderNumberingBytesArchiveAndSymlinkSafety() throws {
        let originalBytes = "# Plain Note\n\nNo frontmatter added.\n"
        try writeFile("Projects/Spec.md", content: originalBytes)

        let copy1 = try FolderMover.duplicateNote(atRelativePath: "Projects/Spec.md", in: vaultRoot)
        XCTAssertEqual(copy1.copyRelativePath, "Projects/Spec Copy.md")
        XCTAssertEqual(
            try String(contentsOf: vaultRoot.appendingPathComponent(copy1.copyRelativePath), encoding: .utf8),
            originalBytes
        )

        let copy2 = try FolderMover.duplicateNote(atRelativePath: "Projects/Spec.md", in: vaultRoot)
        XCTAssertEqual(copy2.copyRelativePath, "Projects/Spec Copy 2.md")

        // Duplicating "Spec Copy.md" continues numbering instead of "Spec Copy Copy.md"
        let copy3 = try FolderMover.duplicateNote(atRelativePath: "Projects/Spec Copy.md", in: vaultRoot)
        XCTAssertEqual(copy3.copyRelativePath, "Projects/Spec Copy 3.md")

        // Archived folder duplication preserves `_archive/` location
        try writeFile("_archive/Old/Sub/Doc.md", content: "# Doc\n")
        let archCopy = try FolderMover.duplicateFolder(atRelativePath: "_archive/Old", in: vaultRoot)
        XCTAssertEqual(archCopy.copyRelativePath, "_archive/Old Copy")
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive/Old Copy/Sub/Doc.md")))

        // Symlink inside folder rejects copy and leaves no partial copy behind
        let outside = tempRoot.appendingPathComponent("secret.txt")
        try "secret".write(to: outside, atomically: true, encoding: .utf8)
        try writeFile("HasLink/Good.md", content: "# Good\n")
        try FileManager.default.createSymbolicLink(
            at: vaultRoot.appendingPathComponent("HasLink/Escape.txt"),
            withDestinationURL: outside
        )
        XCTAssertThrowsError(try FolderMover.duplicateFolder(atRelativePath: "HasLink", in: vaultRoot)) { error in
            XCTAssertEqual(error as? FolderMoveError, .unsafeSymlinkDescendant("HasLink/Escape.txt"))
        }
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("HasLink Copy")))
        let rootEntries = try FileManager.default.contentsOfDirectory(atPath: vaultRoot.path)
        XCTAssertFalse(rootEntries.contains(where: { $0.hasPrefix(".slate-copy-") }))
    }

    func testDuplicateFolderHandlesReadOnlySubfolder() throws {
        try writeFile("ReadOnlyTree/Locked/Note.md", content: "# Locked\n")
        let lockedDir = vaultRoot.appendingPathComponent("ReadOnlyTree/Locked")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lockedDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path)
            let copiedLocked = vaultRoot.appendingPathComponent("ReadOnlyTree Copy/Locked")
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: copiedLocked.path)
        }

        let copy = try FolderMover.duplicateFolder(atRelativePath: "ReadOnlyTree", in: vaultRoot)
        XCTAssertEqual(copy.copyRelativePath, "ReadOnlyTree Copy")
        let copiedNote = vaultRoot.appendingPathComponent("ReadOnlyTree Copy/Locked/Note.md")
        XCTAssertEqual(try String(contentsOf: copiedNote, encoding: .utf8), "# Locked\n")
        let copiedPerms = (try FileManager.default.attributesOfItem(
            atPath: vaultRoot.appendingPathComponent("ReadOnlyTree Copy/Locked").path
        )[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(copiedPerms, 0o555)
    }
}
