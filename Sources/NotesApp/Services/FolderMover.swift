import Foundation
import Darwin
import UniformTypeIdentifiers

enum FolderMoveError: LocalizedError, Equatable {
    case invalidPath(String)
    case invalidName(String)
    case unsafeSymlinkAncestor(String)
    case unsafeSymlinkDescendant(String)
    case packageNotSupported(String)
    case archiveCaseConflict(String)
    case overlappingPaths
    case sourceNotDirectory(String)
    case sourceNotRegularFile(String)
    case destinationExists(String)
    case conflictingAttachment(String)
    case typeConflict(String)
    case undoConflict(String)

    var errorDescription: String? {
        switch self {
        case .invalidPath(let path):
            return "Invalid folder path: \(path)"
        case .invalidName(let name):
            return "Invalid name \"\(name)\". Use a single non-hidden name without path separators."
        case .unsafeSymlinkAncestor(let path):
            return "Refusing to move through or onto symlinked path: \(path)"
        case .unsafeSymlinkDescendant(let path):
            return "Refusing to copy folder containing symlink: \(path)"
        case .packageNotSupported(let path):
            return "macOS packages are not supported for this action: \(path)"
        case .archiveCaseConflict(let actualName):
            return "Vault contains \"\(actualName)\" with different casing than \"_archive\". Rename it to \"_archive\" before archiving folders."
        case .overlappingPaths:
            return "Source and destination folders overlap."
        case .sourceNotDirectory(let path):
            return "Folder does not exist on disk: \(path)"
        case .sourceNotRegularFile(let path):
            return "Note does not exist as a regular Markdown file on disk: \(path)"
        case .destinationExists(let path):
            return "\"\(path)\" already exists."
        case .conflictingAttachment(let path):
            return "Destination already contains attachment \"\(path)\". Move or rename it before archiving/restoring."
        case .typeConflict(let path):
            return "Destination has a file/folder type conflict at \"\(path)\"."
        case .undoConflict(let path):
            return "Could not undo cleanly because \"\(path)\" now exists at the original location."
        }
    }
}

struct NoteRenameResult: Sendable, Equatable {
    let fromRelativePath: String
    let toRelativePath: String
}

struct FolderRenameResult: Sendable, Equatable {
    let fromRelativePath: String
    let toRelativePath: String
}

struct NoteDuplicateResult: Sendable, Equatable {
    let sourceRelativePath: String
    let copyRelativePath: String
}

struct FolderDuplicateResult: Sendable, Equatable {
    let sourceRelativePath: String
    let copyRelativePath: String
}

struct NoteMoveResult: Sendable, Equatable {
    let fromRelativePath: String
    let toRelativePath: String
    let wasRenamed: Bool
    let createdDirectories: [URL]
}

struct NoteMoveUndoResult: Sendable, Equatable {
    let restoredRelativePath: String
    let wasRenamed: Bool
}

struct FolderMoveLedger: Sendable, Equatable {
    struct Entry: Sendable, Equatable {
        let from: URL
        let to: URL
    }

    var movedEntries: [Entry] = []
    var createdDirectories: [URL] = []
    var removedSourceDirectories: [URL] = []
    var renamedFileCount: Int = 0
}

struct FolderReverseResult: Sendable, Equatable {
    let restoredCount: Int
    let skippedMissingCount: Int
    let renamedConflictCount: Int
    /// Maps each original pre-move path (`from`) to the path where Undo placed it (`to`).
    let restoredEntries: [FolderMoveLedger.Entry]
    let movedEntries: [FolderMoveLedger.Entry]
}

enum FolderMover {
    static let ignoredTopLevel: Set<String> = [".git", ".obsidian", ".obsidian.mobile", ".DS_Store"]

    static func isIgnoredTopLevel(_ name: String) -> Bool {
        ignoredTopLevel.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    private static func validatedComponents(
        of relativePath: String,
        allowBareArchiveRoot: Bool
    ) throws -> [String] {
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.hasSuffix("/") else {
            throw FolderMoveError.invalidPath(relativePath)
        }

        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw FolderMoveError.invalidPath(relativePath)
        }

        let first = components[0]
        if isIgnoredTopLevel(first) {
            throw FolderMoveError.invalidPath(relativePath)
        }
        if first.lowercased() == "_archive" {
            guard first == "_archive" else {
                throw FolderMoveError.invalidPath(relativePath)
            }
            if !allowBareArchiveRoot && components.count < 2 {
                throw FolderMoveError.invalidPath(relativePath)
            }
            if components.dropFirst().contains(where: { isIgnoredTopLevel($0) }) {
                throw FolderMoveError.invalidPath(relativePath)
            }
        }
        return components
    }

    /// Validates a vault-relative folder path (e.g. "Projects/Alpha" or "_archive/Projects/Alpha").
    /// Rejects vault root, `_archive` root, ignored system folders, path traversal, and symlinked ancestors.
    static func validateFolderPath(
        _ relativePath: String,
        in vaultRoot: URL,
        expectingArchived: Bool? = nil
    ) throws -> URL {
        let components = try validatedComponents(of: relativePath, allowBareArchiveRoot: false)
        let first = components[0]
        if let expectingArchived {
            if expectingArchived {
                guard first == "_archive", components.count >= 2 else {
                    throw FolderMoveError.invalidPath(relativePath)
                }
            } else {
                guard first.lowercased() != "_archive" else {
                    throw FolderMoveError.invalidPath(relativePath)
                }
            }
        }

        return try validateRelativeComponents(components, inside: vaultRoot, allowSymlinkLeaf: false)
    }

    private static func verifyArchiveRootCasing(in vaultRoot: URL) throws {
        let canonicalVault = canonicalVaultRoot(vaultRoot)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: canonicalVault.path) else {
            return
        }
        if let mismatched = entries.first(where: { $0.lowercased() == "_archive" && $0 != "_archive" }) {
            throw FolderMoveError.archiveCaseConflict(mismatched)
        }
    }

    /// Validates that an arbitrary URL stays within `vaultRoot` and traverses no symlinked existing directories.
    static func validateExistingAncestors(
        of targetURL: URL,
        inside vaultRoot: URL,
        allowSymlinkLeaf: Bool = false,
        forIndexedNote: Bool = false
    ) throws -> URL {
        let canonicalVault = canonicalVaultRoot(vaultRoot)
        let candidate = canonicalizedCandidate(targetURL, vaultRoot: vaultRoot, canonicalVault: canonicalVault)
        let prefix = canonicalVault.path.hasSuffix("/") ? canonicalVault.path : canonicalVault.path + "/"
        guard candidate.path.hasPrefix(prefix) else {
            throw FolderMoveError.invalidPath(targetURL.path)
        }
        let rel = String(candidate.path.dropFirst(prefix.count))
        let components = rel.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw FolderMoveError.invalidPath(targetURL.path)
        }
        return try validateRelativeComponents(
            components, inside: canonicalVault, allowSymlinkLeaf: allowSymlinkLeaf, forIndexedNote: forIndexedNote
        )
    }

    /// Returns a non-colliding URL using `lstat` (so broken symlinks are not overwritten).
    /// Directories append `" 2"` directly to the folder name (preserving dotted names like `"v1.2"` -> `"v1.2 2"`).
    /// Extensionless files omit the trailing dot (`"README"` -> `"README 2"`).
    static func uniqueURL(for url: URL, isDirectory: Bool, reservedNames: Set<String> = []) -> URL {
        func available(_ candidate: URL) -> Bool {
            !reservedNames.contains(candidate.lastPathComponent.lowercased()) && !itemExists(at: candidate)
        }
        if available(url) { return url }
        let dir = url.deletingLastPathComponent()
        var counter = 2
        if isDirectory {
            let base = url.lastPathComponent
            while true {
                let candidate = dir.appendingPathComponent("\(base) \(counter)")
                if available(candidate) { return candidate }
                counter += 1
            }
        } else {
            let ext = url.pathExtension
            let base = ext.isEmpty ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
            while true {
                let name = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
                let candidate = dir.appendingPathComponent(name)
                if available(candidate) { return candidate }
                counter += 1
            }
        }
    }

    /// Moves a directory from `src` to `dst` inside `vaultRoot`.
    /// Uses a single atomic `moveItem` when `dst` does not exist; otherwise merges directory contents
    /// safely without overwriting files, with best-effort rollback if a step fails.
    static func mergeMove(
        from rawSrc: URL,
        to rawDst: URL,
        inside vaultRoot: URL
    ) throws -> FolderMoveLedger {
        let canonicalVault = canonicalVaultRoot(vaultRoot)
        let src = try validateExistingAncestors(of: rawSrc, inside: vaultRoot, allowSymlinkLeaf: false)
        let dst = try validateExistingAncestors(of: rawDst, inside: vaultRoot, allowSymlinkLeaf: false)

        guard isRealDirectory(at: src) else {
            throw FolderMoveError.sourceNotDirectory(relativeDisplayPath(of: src, vaultRoot: canonicalVault))
        }
        if pathsOverlap(src, dst) {
            throw FolderMoveError.overlappingPaths
        }

        return try performDirectoryMove(from: src, to: dst, canonicalVault: canonicalVault)
    }

    /// Restores a directory from an external location (such as macOS Trash) back into `vaultRoot`.
    /// Validates destination ancestors stay inside `vaultRoot`, never overwrites files, and rolls back on failure.
    static func restoreDirectory(
        from externalSrc: URL,
        to rawDst: URL,
        inside vaultRoot: URL
    ) throws -> FolderMoveLedger {
        let canonicalVault = canonicalVaultRoot(vaultRoot)
        let src = externalSrc.standardizedFileURL
        let dst = try validateExistingAncestors(of: rawDst, inside: vaultRoot, allowSymlinkLeaf: false)

        guard isRealDirectory(at: src) else {
            throw FolderMoveError.sourceNotDirectory(src.lastPathComponent)
        }
        if pathsOverlap(src, dst) {
            throw FolderMoveError.overlappingPaths
        }

        return try performDirectoryMove(from: src, to: dst, canonicalVault: canonicalVault)
    }

    private static func performDirectoryMove(
        from src: URL,
        to dst: URL,
        canonicalVault: URL
    ) throws -> FolderMoveLedger {
        let fm = FileManager.default
        var ledger = FolderMoveLedger()

        if !itemExists(at: dst) {
            do {
                try createMissingParents(of: dst, inside: canonicalVault, ledger: &ledger)
                try fm.moveItem(at: src, to: dst)
                ledger.movedEntries.append(.init(from: src, to: dst))
                return ledger
            } catch {
                rollback(ledger)
                throw error
            }
        }

        guard isRealDirectory(at: dst) else {
            throw FolderMoveError.typeConflict(relativeDisplayPath(of: dst, vaultRoot: canonicalVault))
        }

        try preflightMerge(from: src, to: dst, vaultRoot: canonicalVault)

        do {
            try executeMerge(from: src, to: dst, vaultRoot: canonicalVault, ledger: &ledger)
            return ledger
        } catch {
            rollback(ledger)
            throw error
        }
    }

    /// Reverses a previous `mergeMove` ledger in reverse order without overwriting newly created files.
    static func reverse(
        _ ledger: FolderMoveLedger,
        inside vaultRoot: URL
    ) throws -> FolderReverseResult {
        let canonicalVault = canonicalVaultRoot(vaultRoot)
        let fm = FileManager.default

        // Validate destination ancestors before mutating anything.
        for dir in ledger.removedSourceDirectories {
            let validated = try validateExistingAncestors(of: dir, inside: vaultRoot, allowSymlinkLeaf: false)
            if itemExists(at: validated) && !isRealDirectory(at: validated) {
                throw FolderMoveError.undoConflict(relativeDisplayPath(of: validated, vaultRoot: canonicalVault))
            }
        }
        for entry in ledger.movedEntries {
            _ = try validateExistingAncestors(of: entry.from, inside: vaultRoot, allowSymlinkLeaf: true)
            _ = try validateExistingAncestors(of: entry.to, inside: vaultRoot, allowSymlinkLeaf: true)
        }

        // Pre-flight non-overwritable collisions so partial reverse is avoided where detectable.
        for entry in ledger.movedEntries where itemExists(at: entry.to) && itemExists(at: entry.from) {
            let toIsDir = isRealDirectory(at: entry.to)
            let fromIsDir = isRealDirectory(at: entry.from)
            if toIsDir && fromIsDir {
                try preflightMerge(from: entry.to, to: entry.from, vaultRoot: canonicalVault)
            } else if !toIsDir && !fromIsDir && entry.to.pathExtension.lowercased() == "md" {
                continue
            } else {
                throw FolderMoveError.undoConflict(relativeDisplayPath(of: entry.from, vaultRoot: canonicalVault))
            }
        }

        var reverseLedger = FolderMoveLedger()
        var restoredCount = 0
        var skippedMissingCount = 0
        var renamedConflictCount = 0
        var restoredEntries: [FolderMoveLedger.Entry] = []

        do {
            // 1. Recreate source directories removed during merge (shallowest first).
            for dir in ledger.removedSourceDirectories.reversed() where !itemExists(at: dir) {
                try createMissingParents(of: dir, inside: canonicalVault, ledger: &reverseLedger)
                if !itemExists(at: dir) {
                    try fm.createDirectory(at: dir, withIntermediateDirectories: false)
                    reverseLedger.createdDirectories.append(dir)
                }
            }

            // 2. Replay unconflicted entries first so conflict renames never steal another entry's original path.
            let reversedEntries = Array(ledger.movedEntries.reversed())
            let orderedEntries = reversedEntries.filter { !itemExists(at: $0.from) }
                + reversedEntries.filter { itemExists(at: $0.from) }
            for entry in orderedEntries {
                guard itemExists(at: entry.to) else {
                    skippedMissingCount += 1
                    continue
                }
                try createMissingParents(of: entry.from, inside: canonicalVault, ledger: &reverseLedger)

                if !itemExists(at: entry.from) {
                    try fm.moveItem(at: entry.to, to: entry.from)
                    reverseLedger.movedEntries.append(.init(from: entry.to, to: entry.from))
                    restoredCount += 1
                    restoredEntries.append(.init(from: entry.from, to: entry.from))
                } else if isRealDirectory(at: entry.to) && isRealDirectory(at: entry.from) {
                    let mergeLedger = try mergeMove(from: entry.to, to: entry.from, inside: canonicalVault)
                    reverseLedger.movedEntries.append(contentsOf: mergeLedger.movedEntries)
                    reverseLedger.createdDirectories.append(contentsOf: mergeLedger.createdDirectories)
                    reverseLedger.removedSourceDirectories.append(contentsOf: mergeLedger.removedSourceDirectories)
                    restoredCount += 1
                    renamedConflictCount += mergeLedger.renamedFileCount
                    let toPrefix = entry.to.path.hasSuffix("/") ? entry.to.path : entry.to.path + "/"
                    for moved in mergeLedger.movedEntries {
                        if moved.from.path.hasPrefix(toPrefix) {
                            let relSuffix = String(moved.from.path.dropFirst(toPrefix.count))
                            let originalLocation = entry.from.appendingPathComponent(relSuffix)
                            restoredEntries.append(.init(from: originalLocation, to: moved.to))
                        }
                    }
                } else if !isRealDirectory(at: entry.to) && !isRealDirectory(at: entry.from) &&
                            entry.to.pathExtension.lowercased() == "md" {
                    let safeDest = uniqueURL(for: entry.from, isDirectory: false)
                    try fm.moveItem(at: entry.to, to: safeDest)
                    reverseLedger.movedEntries.append(.init(from: entry.to, to: safeDest))
                    restoredCount += 1
                    renamedConflictCount += 1
                    restoredEntries.append(.init(from: entry.from, to: safeDest))
                } else {
                    throw FolderMoveError.undoConflict(relativeDisplayPath(of: entry.from, vaultRoot: canonicalVault))
                }
            }
        } catch {
            rollback(reverseLedger)
            throw error
        }

        // 3. Remove directories created by the forward move if now empty (deepest first).
        removeEmptyDirectories(ledger.createdDirectories.reversed())

        return FolderReverseResult(
            restoredCount: restoredCount,
            skippedMissingCount: skippedMissingCount,
            renamedConflictCount: renamedConflictCount,
            restoredEntries: restoredEntries,
            movedEntries: reverseLedger.movedEntries
        )
    }

    // MARK: - Note Move & Undo

    static func isRegularFile(at url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attrs[.type] as? FileAttributeType else {
            return false
        }
        return type == .typeRegular
    }

    /// Validates a vault-relative Markdown note path (e.g. "Projects/Spec.md", "Loose.md", or "_archive/Spec.md").
    static func validateNotePath(_ relativePath: String, in vaultRoot: URL) throws -> URL {
        let components = try validatedComponents(of: relativePath, allowBareArchiveRoot: false)
        guard let fileName = components.last,
              URL(fileURLWithPath: fileName).pathExtension.lowercased() == "md" else {
            throw FolderMoveError.invalidPath(relativePath)
        }

        let url = try validateRelativeComponents(components, inside: vaultRoot, allowSymlinkLeaf: false)
        guard isRegularFile(at: url) else {
            throw FolderMoveError.sourceNotRegularFile(relativePath)
        }
        return url
    }

    /// Validates a vault-relative destination folder for a note move.
    /// Allows `""` (vault root), `"_archive"` (archive root), active folders, and `"_archive/..."` folders.
    static func validateNoteDestinationFolder(_ relativeFolderPath: String, in vaultRoot: URL) throws -> URL {
        let canonicalVault = canonicalVaultRoot(vaultRoot)
        if relativeFolderPath.isEmpty {
            return canonicalVault
        }

        let components = try validatedComponents(of: relativeFolderPath, allowBareArchiveRoot: true)
        let dirURL = try validateRelativeComponents(components, inside: vaultRoot, allowSymlinkLeaf: false)
        if itemExists(at: dirURL) && !isRealDirectory(at: dirURL) {
            throw FolderMoveError.typeConflict(relativeFolderPath)
        }
        return dirURL
    }

    /// Moves a single Markdown note into `destinationFolder` inside `vaultRoot`.
    /// Returns `nil` when the note is already in `destinationFolder` (no-op).
    /// Never overwrites an existing file or broken symlink at the destination.
    static func moveNote(
        fromRelativePath sourceRelPath: String,
        toFolder destinationFolder: String,
        in vaultRoot: URL
    ) throws -> NoteMoveResult? {
        let canonicalVault = canonicalVaultRoot(vaultRoot)
        let srcURL = try validateNotePath(sourceRelPath, in: vaultRoot)
        let dstDirURL = try validateNoteDestinationFolder(destinationFolder, in: vaultRoot)

        let srcParentPath = canonicalPath(of: srcURL.deletingLastPathComponent())
        let dstDirPath = canonicalPath(of: dstDirURL)
        if srcParentPath == dstDirPath {
            return nil
        }

        let fm = FileManager.default
        var ledger = FolderMoveLedger()
        do {
            if !itemExists(at: dstDirURL) {
                try createMissingParents(of: dstDirURL, inside: canonicalVault, ledger: &ledger)
                try fm.createDirectory(at: dstDirURL, withIntermediateDirectories: false)
                ledger.createdDirectories.append(dstDirURL)
            }

            let desiredDst = dstDirURL.appendingPathComponent(srcURL.lastPathComponent)
            let uniqueDst = uniqueURL(for: desiredDst, isDirectory: false)
            _ = try validateExistingAncestors(of: uniqueDst, inside: vaultRoot, allowSymlinkLeaf: false)

            try fm.moveItem(at: srcURL, to: uniqueDst)
            if sourceRelPath.hasPrefix("_archive/") {
                pruneEmptyArchiveDirectories(containingRelativePath: sourceRelPath, in: vaultRoot)
            }

            return NoteMoveResult(
                fromRelativePath: sourceRelPath,
                toRelativePath: movedRelativePath(of: uniqueDst, vaultRoot: canonicalVault),
                wasRenamed: uniqueDst.lastPathComponent != srcURL.lastPathComponent,
                createdDirectories: ledger.createdDirectories
            )
        } catch {
            removeEmptyDirectories(ledger.createdDirectories.reversed())
            throw error
        }
    }

    /// Reverses a previous `moveNote` without overwriting any file created at the original path in the meantime.
    static func undoNoteMove(
        _ moveResult: NoteMoveResult,
        in vaultRoot: URL
    ) throws -> NoteMoveUndoResult {
        let canonicalVault = canonicalVaultRoot(vaultRoot)
        let currentURL = try validateNotePath(moveResult.toRelativePath, in: vaultRoot)
        let originalFolder = (moveResult.fromRelativePath as NSString).deletingLastPathComponent
        let originalDirURL = try validateNoteDestinationFolder(originalFolder, in: vaultRoot)

        let fm = FileManager.default
        var undoLedger = FolderMoveLedger()
        do {
            if !itemExists(at: originalDirURL) {
                try createMissingParents(of: originalDirURL, inside: canonicalVault, ledger: &undoLedger)
                try fm.createDirectory(at: originalDirURL, withIntermediateDirectories: false)
                undoLedger.createdDirectories.append(originalDirURL)
            }

            let desiredDst = originalDirURL.appendingPathComponent((moveResult.fromRelativePath as NSString).lastPathComponent)
            let safeDst = uniqueURL(for: desiredDst, isDirectory: false)
            _ = try validateExistingAncestors(of: safeDst, inside: vaultRoot, allowSymlinkLeaf: false)

            try fm.moveItem(at: currentURL, to: safeDst)
            removeEmptyDirectories(moveResult.createdDirectories.reversed())

            return NoteMoveUndoResult(
                restoredRelativePath: movedRelativePath(of: safeDst, vaultRoot: canonicalVault),
                wasRenamed: safeDst.lastPathComponent != desiredDst.lastPathComponent
            )
        } catch {
            removeEmptyDirectories(undoLedger.createdDirectories.reversed())
            throw error
        }
    }

    private static func canonicalPath(of url: URL) -> String {
        (try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath) ?? url.standardizedFileURL.path
    }

    // A merge may reuse an existing parent with different casing on APFS.
    // Resolve only the parent; a moved leaf may itself be a symlink.
    static func movedRelativePath(of url: URL, vaultRoot: URL) -> String {
        let parent = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        return relativeDisplayPath(of: parent.appendingPathComponent(url.lastPathComponent), vaultRoot: vaultRoot)
    }

    // MARK: - Single-Component Name Validation, Rename & Duplicate

    static func validateSingleName(
        _ rawName: String,
        allowReservedArchive: Bool = false
    ) throws -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasForbiddenScalar = trimmed.unicodeScalars.contains { scalar in
            scalar == "/" || scalar == "\\" || scalar == ":" || scalar == "\0"
        }
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              trimmed.unicodeScalars.first != ".",
              !hasForbiddenScalar,
              !isIgnoredTopLevel(trimmed) else {
            throw FolderMoveError.invalidName(trimmed)
        }
        if !allowReservedArchive && trimmed.lowercased() == "_archive" {
            throw FolderMoveError.invalidName(trimmed)
        }
        return trimmed
    }

    static func hasDotComponent(_ relativePath: String) -> Bool {
        relativePath.split(separator: "/").contains(where: { $0.unicodeScalars.first == "." })
    }

    private static func isPackageFileName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty else { return false }
        return UTType(filenameExtension: ext)?.conforms(to: .package) == true
    }

    /// Renames a single Markdown note in place within its current folder.
    /// Handles case-only renames on case-insensitive APFS via a unique temporary sibling hop with rollback.
    /// Returns `nil` when the filename is unchanged.
    static func renameNote(
        fromRelativePath sourceRelPath: String,
        toTitle rawNewTitle: String,
        in vaultRoot: URL
    ) throws -> NoteRenameResult? {
        let canonicalVault = canonicalVaultRoot(vaultRoot)
        let srcURL = try validateNotePath(sourceRelPath, in: vaultRoot)

        var stemInput = rawNewTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        // If the input already matches the current filename stem verbatim (e.g. "Guide.md" for "Guide.md.md"),
        // treat it as a no-op before stripping any optional ".md" suffix.
        if "\(stemInput).md" == srcURL.lastPathComponent {
            return nil
        }
        if stemInput.lowercased().hasSuffix(".md") {
            let stripped = String(stemInput.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty {
                stemInput = stripped
            }
        }
        let cleanTitle = try validateSingleName(stemInput, allowReservedArchive: true)
        let newFileName = "\(cleanTitle).md"
        if srcURL.lastPathComponent == newFileName {
            return nil
        }

        let srcParent = srcURL.deletingLastPathComponent()
        let dstURL = srcParent.appendingPathComponent(newFileName)
        guard canonicalPath(of: dstURL.deletingLastPathComponent()) == canonicalPath(of: srcParent) else {
            throw FolderMoveError.invalidName(rawNewTitle)
        }
        _ = try validateExistingAncestors(of: dstURL, inside: vaultRoot, allowSymlinkLeaf: false)

        try performSiblingRename(from: srcURL, to: dstURL, canonicalVault: canonicalVault)
        return NoteRenameResult(
            fromRelativePath: relativeDisplayPath(of: srcURL, vaultRoot: canonicalVault),
            toRelativePath: relativeDisplayPath(of: dstURL, vaultRoot: canonicalVault)
        )
    }

    /// Renames a folder in place within its current parent directory (active or inside `_archive/`).
    /// Rejects dot-folders, vault-root reserved `_archive`, macOS package names, collisions, traversal, and symlinked paths.
    /// Handles case-only renames on case-insensitive APFS via a unique temporary sibling hop with rollback.
    /// Returns `nil` when the folder name is unchanged.
    static func renameFolder(
        fromRelativePath sourceRelPath: String,
        toName rawNewName: String,
        in vaultRoot: URL
    ) throws -> FolderRenameResult? {
        guard !hasDotComponent(sourceRelPath) else {
            throw FolderMoveError.invalidPath(sourceRelPath)
        }
        let canonicalVault = canonicalVaultRoot(vaultRoot)
        let srcURL = try validateFolderPath(sourceRelPath, in: vaultRoot)
        guard isRealDirectory(at: srcURL) else {
            throw FolderMoveError.sourceNotDirectory(sourceRelPath)
        }
        if isPackageDirectory(at: srcURL) {
            throw FolderMoveError.packageNotSupported(
                relativeDisplayPath(of: srcURL, vaultRoot: canonicalVault)
            )
        }

        let srcParent = srcURL.deletingLastPathComponent()
        let isVaultRootChild = canonicalPath(of: srcParent) == canonicalPath(of: canonicalVault)
        let cleanName = try validateSingleName(rawNewName, allowReservedArchive: !isVaultRootChild)
        if srcURL.lastPathComponent == cleanName {
            return nil
        }
        if isPackageFileName(cleanName) {
            throw FolderMoveError.packageNotSupported(cleanName)
        }

        let dstURL = srcParent.appendingPathComponent(cleanName)
        guard canonicalPath(of: dstURL.deletingLastPathComponent()) == canonicalPath(of: srcParent) else {
            throw FolderMoveError.invalidName(rawNewName)
        }
        _ = try validateExistingAncestors(of: dstURL, inside: vaultRoot, allowSymlinkLeaf: false)

        try performSiblingRename(from: srcURL, to: dstURL, canonicalVault: canonicalVault)
        if isPackageDirectory(at: dstURL) {
            try? performSiblingRename(from: dstURL, to: srcURL, canonicalVault: canonicalVault)
            throw FolderMoveError.packageNotSupported(
                relativeDisplayPath(of: dstURL, vaultRoot: canonicalVault)
            )
        }
        return FolderRenameResult(
            fromRelativePath: relativeDisplayPath(of: srcURL, vaultRoot: canonicalVault),
            toRelativePath: relativeDisplayPath(of: dstURL, vaultRoot: canonicalVault)
        )
    }

    /// Reverses a previous sibling rename back to the exact original filename without normalizing
    /// or re-filtering the original name, while still enforcing vault containment, symlink, and collision safety.
    static func restoreSiblingRename(
        fromRelativePath currentRelPath: String,
        toExactRelativePath originalRelPath: String,
        isDirectory: Bool,
        in vaultRoot: URL
    ) throws {
        let canonicalVault = canonicalVaultRoot(vaultRoot)
        let srcURL: URL
        if isDirectory {
            srcURL = try validateFolderPath(currentRelPath, in: vaultRoot)
            guard isRealDirectory(at: srcURL) else {
                throw FolderMoveError.sourceNotDirectory(currentRelPath)
            }
        } else {
            srcURL = try validateNotePath(currentRelPath, in: vaultRoot)
        }

        let dstURL = canonicalVault.appendingPathComponent(originalRelPath)
        _ = try validateExistingAncestors(of: dstURL, inside: vaultRoot, allowSymlinkLeaf: false)
        guard canonicalPath(of: srcURL.deletingLastPathComponent()) == canonicalPath(of: dstURL.deletingLastPathComponent()) else {
            throw FolderMoveError.invalidPath(originalRelPath)
        }
        if srcURL.lastPathComponent == dstURL.lastPathComponent {
            return
        }
        try performSiblingRename(from: srcURL, to: dstURL, canonicalVault: canonicalVault)
    }

    private static func performSiblingRename(
        from srcURL: URL,
        to dstURL: URL,
        canonicalVault: URL
    ) throws {
        let fm = FileManager.default
        if itemExists(at: dstURL) {
            let isCaseOnlySameItem =
                srcURL.lastPathComponent.caseInsensitiveCompare(dstURL.lastPathComponent) == .orderedSame
                && canonicalPath(of: srcURL) == canonicalPath(of: dstURL)
            guard isCaseOnlySameItem else {
                throw FolderMoveError.destinationExists(
                    relativeDisplayPath(of: dstURL, vaultRoot: canonicalVault)
                )
            }

            let parent = srcURL.deletingLastPathComponent()
            var tempURL: URL
            repeat {
                tempURL = parent.appendingPathComponent(".slate-rename-\(UUID().uuidString)")
            } while itemExists(at: tempURL)

            try fm.moveItem(at: srcURL, to: tempURL)
            do {
                try fm.moveItem(at: tempURL, to: dstURL)
            } catch {
                try? fm.moveItem(at: tempURL, to: srcURL)
                throw error
            }
            return
        }

        try fm.moveItem(at: srcURL, to: dstURL)
    }

    /// Strips a trailing `" Copy"` or `" Copy <N>"` suffix so duplicating `"Foo Copy"` yields `"Foo Copy 2"`.
    private static func copyBaseName(from stem: String) -> String {
        if stem.hasSuffix(" Copy") {
            let stripped = String(stem.dropLast(" Copy".count))
            if !stripped.isEmpty { return stripped }
        }
        if let range = stem.range(of: " Copy ", options: .backwards) {
            let suffix = stem[range.upperBound...]
            if !suffix.isEmpty && suffix.allSatisfy(\.isNumber) {
                let stripped = String(stem[..<range.lowerBound])
                if !stripped.isEmpty { return stripped }
            }
        }
        return stem
    }

    /// Allocates a unique sibling copy URL (`<name> Copy`, `<name> Copy 2`, ...),
    /// checking both `lstat` and case-insensitive directory entries.
    static func nextCopyURL(for srcURL: URL, isDirectory: Bool) -> URL {
        let dir = srcURL.deletingLastPathComponent()
        let existingLower = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.map { $0.lowercased() } ?? []
        )
        let ext = isDirectory ? "" : srcURL.pathExtension
        let rawStem = (isDirectory || ext.isEmpty)
            ? srcURL.lastPathComponent
            : srcURL.deletingPathExtension().lastPathComponent
        let base = copyBaseName(from: rawStem)

        func makeCandidate(counter: Int) -> URL {
            let stem = counter == 1 ? "\(base) Copy" : "\(base) Copy \(counter)"
            let name = ext.isEmpty ? stem : "\(stem).\(ext)"
            return dir.appendingPathComponent(name)
        }

        var counter = 1
        while true {
            let candidate = makeCandidate(counter: counter)
            if !itemExists(at: candidate) && !existingLower.contains(candidate.lastPathComponent.lowercased()) {
                return candidate
            }
            counter += 1
        }
    }

    /// Duplicates a single Markdown note into a unique sibling copy without mutating its bytes or frontmatter.
    static func duplicateNote(
        atRelativePath sourceRelPath: String,
        in vaultRoot: URL
    ) throws -> NoteDuplicateResult {
        let canonicalVault = canonicalVaultRoot(vaultRoot)
        let srcURL = try validateNotePath(sourceRelPath, in: vaultRoot)
        let dstURL = nextCopyURL(for: srcURL, isDirectory: false)
        _ = try validateExistingAncestors(of: dstURL, inside: vaultRoot, allowSymlinkLeaf: false)

        try FileManager.default.copyItem(at: srcURL, to: dstURL)
        return NoteDuplicateResult(
            sourceRelativePath: relativeDisplayPath(of: srcURL, vaultRoot: canonicalVault),
            copyRelativePath: relativeDisplayPath(of: dstURL, vaultRoot: canonicalVault)
        )
    }

    /// Recursively duplicates a folder into a unique sibling copy (`<name> Copy`, `<name> Copy 2`, ...),
    /// preserving active vs `_archive/` location. Rejects symlinks, macOS packages, dot-folders, and traversal.
    /// Copies into a hidden temporary sibling first so no partial copy is exposed on failure.
    static func duplicateFolder(
        atRelativePath sourceRelPath: String,
        in vaultRoot: URL,
        beforePublish: ((URL) -> Void)? = nil
    ) throws -> FolderDuplicateResult {
        guard !hasDotComponent(sourceRelPath) else {
            throw FolderMoveError.invalidPath(sourceRelPath)
        }
        let canonicalVault = canonicalVaultRoot(vaultRoot)
        let srcURL = try validateFolderPath(sourceRelPath, in: vaultRoot)
        guard isRealDirectory(at: srcURL) else {
            throw FolderMoveError.sourceNotDirectory(sourceRelPath)
        }
        if isPackageDirectory(at: srcURL) {
            throw FolderMoveError.packageNotSupported(
                relativeDisplayPath(of: srcURL, vaultRoot: canonicalVault)
            )
        }

        let dstURL = nextCopyURL(for: srcURL, isDirectory: true)
        _ = try validateExistingAncestors(of: dstURL, inside: vaultRoot, allowSymlinkLeaf: false)

        let fm = FileManager.default
        let parent = srcURL.deletingLastPathComponent()
        var tempURL: URL
        repeat {
            tempURL = parent.appendingPathComponent(".slate-copy-\(UUID().uuidString)")
        } while itemExists(at: tempURL)

        do {
            try fm.createDirectory(
                at: tempURL,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            try copyDirectoryContents(from: srcURL, to: tempURL, canonicalVault: canonicalVault)
            if let perms = (try? fm.attributesOfItem(atPath: srcURL.path))?[.posixPermissions] {
                try? fm.setAttributes([.posixPermissions: perms], ofItemAtPath: tempURL.path)
            }
            beforePublish?(tempURL)
            try fm.moveItem(at: tempURL, to: dstURL)
            return FolderDuplicateResult(
                sourceRelativePath: relativeDisplayPath(of: srcURL, vaultRoot: canonicalVault),
                copyRelativePath: relativeDisplayPath(of: dstURL, vaultRoot: canonicalVault)
            )
        } catch {
            if itemExists(at: tempURL) {
                removeTemporaryTree(at: tempURL)
            }
            throw error
        }
    }

    private static func removeTemporaryTree(at url: URL) {
        let fm = FileManager.default
        if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey]) {
            var dirs: [URL] = [url]
            for case let child as URL in enumerator {
                if (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    dirs.append(child)
                }
            }
            for dir in dirs {
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            }
        } else {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        try? fm.removeItem(at: url)
    }

    static func isPackageDirectory(at url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true
    }

    static func hasPackageComponent(at url: URL, inside vaultRoot: URL) -> Bool {
        let canonicalVault = canonicalVaultRoot(vaultRoot)
        let vaultPath = canonicalPath(of: canonicalVault)
        var current = url.standardizedFileURL.resolvingSymlinksInPath()
        while true {
            let currentPath = canonicalPath(of: current)
            if currentPath == vaultPath || !currentPath.hasPrefix(vaultPath + "/") {
                return false
            }
            if isPackageDirectory(at: current) {
                return true
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                return false
            }
            current = parent
        }
    }

    private static func copyDirectoryContents(
        from srcDir: URL,
        to dstDir: URL,
        canonicalVault: URL
    ) throws {
        let fm = FileManager.default
        let children = try fm.contentsOfDirectory(atPath: srcDir.path).sorted()
        for name in children {
            if name == ".DS_Store" { continue }
            let srcChild = srcDir.appendingPathComponent(name)
            let dstChild = dstDir.appendingPathComponent(name)
            if isSymbolicLink(at: srcChild) {
                throw FolderMoveError.unsafeSymlinkDescendant(
                    relativeDisplayPath(of: srcChild, vaultRoot: canonicalVault)
                )
            }
            if isRealDirectory(at: srcChild) {
                if isPackageDirectory(at: srcChild) {
                    throw FolderMoveError.packageNotSupported(
                        relativeDisplayPath(of: srcChild, vaultRoot: canonicalVault)
                    )
                }
                let sourcePerms = (try? fm.attributesOfItem(atPath: srcChild.path))?[.posixPermissions]
                try fm.createDirectory(
                    at: dstChild,
                    withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700]
                )
                try copyDirectoryContents(from: srcChild, to: dstChild, canonicalVault: canonicalVault)
                if let sourcePerms {
                    try? fm.setAttributes([.posixPermissions: sourcePerms], ofItemAtPath: dstChild.path)
                }
            } else if isRegularFile(at: srcChild) {
                try fm.copyItem(at: srcChild, to: dstChild)
            } else {
                throw FolderMoveError.invalidPath(
                    relativeDisplayPath(of: srcChild, vaultRoot: canonicalVault)
                )
            }
        }
    }

    // MARK: - Internal Helpers

    static func itemExists(at url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    static func isSymbolicLink(at url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attrs[.type] as? FileAttributeType else {
            return false
        }
        return type == .typeSymbolicLink
    }

    static func isRealDirectory(at url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attrs[.type] as? FileAttributeType else {
            return false
        }
        return type == .typeDirectory
    }

    /// Removes empty parent directories inside `_archive` after a single archived note is moved or trashed.
    /// Stops immediately if any directory still contains files (such as attachments) or is a symlink.
    static func pruneEmptyArchiveDirectories(containingRelativePath relativePath: String, in vaultRoot: URL) {
        guard relativePath.hasPrefix("_archive/") else { return }
        let canonicalVault = canonicalVaultRoot(vaultRoot)
        let archiveRoot = canonicalVault.appendingPathComponent("_archive")
        guard !isSymbolicLink(at: archiveRoot), isRealDirectory(at: archiveRoot) else { return }

        let archivePath = archiveRoot.path
        let startURL = canonicalVault.appendingPathComponent(relativePath).deletingLastPathComponent()
        guard let validatedStart = try? validateExistingAncestors(of: startURL, inside: canonicalVault) else {
            return
        }
        var current = validatedStart
        while current.path == archivePath || current.path.hasPrefix(archivePath + "/") {
            guard !isSymbolicLink(at: current), isRealDirectory(at: current), rmdir(current.path) == 0 else {
                break
            }
            if current.path == archivePath { break }
            current = current.deletingLastPathComponent()
        }
    }

    private static func canonicalVaultRoot(_ vaultRoot: URL) -> URL {
        vaultRoot.standardizedFileURL.resolvingSymlinksInPath()
    }

    private static func canonicalizedCandidate(_ url: URL, vaultRoot: URL, canonicalVault: URL) -> URL {
        let stdURL = url.standardizedFileURL
        let stdVault = vaultRoot.standardizedFileURL
        let stdVaultPrefix = stdVault.path.hasSuffix("/") ? stdVault.path : stdVault.path + "/"
        if stdURL.path.hasPrefix(stdVaultPrefix) {
            let rel = String(stdURL.path.dropFirst(stdVaultPrefix.count))
            return canonicalVault.appendingPathComponent(rel)
        }
        return stdURL
    }

    private static func validateRelativeComponents(
        _ components: [String],
        inside vaultRoot: URL,
        allowSymlinkLeaf: Bool,
        forIndexedNote: Bool = false
    ) throws -> URL {
        let canonicalVault = canonicalVaultRoot(vaultRoot)
        // An indexed note already has an exact spelling. Moves and creates must still reject ambiguous roots.
        if !forIndexedNote && components.first == "_archive" {
            try verifyArchiveRootCasing(in: canonicalVault)
        }
        let vaultPrefix = canonicalVault.path.hasSuffix("/") ? canonicalVault.path : canonicalVault.path + "/"
        var current = canonicalVault

        for (index, part) in components.enumerated() {
            current = current.appendingPathComponent(part)
            let isLeaf = index == components.count - 1
            if itemExists(at: current) {
                if isSymbolicLink(at: current) {
                    if !isLeaf || !allowSymlinkLeaf {
                        throw FolderMoveError.unsafeSymlinkAncestor(
                            relativeDisplayPath(of: current, vaultRoot: canonicalVault)
                        )
                    }
                    // Symlink leaf is allowed (e.g. moved as a symlink during reverse); do not resolve it.
                    continue
                }
                if !isLeaf && !isRealDirectory(at: current) {
                    throw FolderMoveError.typeConflict(
                        relativeDisplayPath(of: current, vaultRoot: canonicalVault)
                    )
                }
                let resolved = current.resolvingSymlinksInPath()
                guard resolved.path.hasPrefix(vaultPrefix) else {
                    throw FolderMoveError.unsafeSymlinkAncestor(
                        relativeDisplayPath(of: current, vaultRoot: canonicalVault)
                    )
                }
            }
        }
        return current
    }

    private static func pathsOverlap(_ a: URL, _ b: URL) -> Bool {
        let pa = a.standardizedFileURL.path
        let pb = b.standardizedFileURL.path
        if pa == pb { return true }
        return pa.hasPrefix(pb + "/") || pb.hasPrefix(pa + "/")
    }

    private static func relativeDisplayPath(of url: URL, vaultRoot: URL) -> String {
        let prefix = vaultRoot.path.hasSuffix("/") ? vaultRoot.path : vaultRoot.path + "/"
        if url.path.hasPrefix(prefix) {
            return String(url.path.dropFirst(prefix.count))
        }
        return url.lastPathComponent
    }

    private static func createMissingParents(
        of target: URL,
        inside canonicalVault: URL,
        ledger: inout FolderMoveLedger
    ) throws {
        let fm = FileManager.default
        let parent = target.deletingLastPathComponent()
        guard parent.path != canonicalVault.path else { return }

        var missing: [URL] = []
        var cursor = parent
        while cursor.path != canonicalVault.path && cursor.path.hasPrefix(canonicalVault.path + "/") {
            if itemExists(at: cursor) {
                if isSymbolicLink(at: cursor) {
                    throw FolderMoveError.unsafeSymlinkAncestor(
                        relativeDisplayPath(of: cursor, vaultRoot: canonicalVault)
                    )
                }
                if !isRealDirectory(at: cursor) {
                    throw FolderMoveError.typeConflict(
                        relativeDisplayPath(of: cursor, vaultRoot: canonicalVault)
                    )
                }
                break
            }
            missing.append(cursor)
            cursor = cursor.deletingLastPathComponent()
        }

        for dir in missing.reversed() {
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            ledger.createdDirectories.append(dir)
        }
    }

    private enum MergeChildAction {
        case moveDirectly
        case recurseIntoDirectory
        case dropSourceDSStore
        case moveMarkdownUnique
    }

    private static func classifyMergeChild(
        name: String,
        srcChild: URL,
        dstChild: URL,
        vaultRoot: URL
    ) throws -> MergeChildAction {
        guard itemExists(at: dstChild) else { return .moveDirectly }

        if isSymbolicLink(at: dstChild) {
            throw FolderMoveError.unsafeSymlinkAncestor(relativeDisplayPath(of: dstChild, vaultRoot: vaultRoot))
        }

        let srcIsDir = isRealDirectory(at: srcChild)
        let dstIsDir = isRealDirectory(at: dstChild)

        if srcIsDir && dstIsDir {
            return .recurseIntoDirectory
        }
        if srcIsDir != dstIsDir {
            throw FolderMoveError.typeConflict(relativeDisplayPath(of: dstChild, vaultRoot: vaultRoot))
        }
        if name == ".DS_Store" {
            return .dropSourceDSStore
        }
        if !isSymbolicLink(at: srcChild) && srcChild.pathExtension.lowercased() == "md" {
            return .moveMarkdownUnique
        }
        // Colliding non-.md attachment or symlink: renaming would silently break relative note links.
        throw FolderMoveError.conflictingAttachment(relativeDisplayPath(of: dstChild, vaultRoot: vaultRoot))
    }

    private static func preflightMerge(
        from src: URL,
        to dst: URL,
        vaultRoot: URL
    ) throws {
        let fm = FileManager.default
        let children = try fm.contentsOfDirectory(atPath: src.path).sorted()
        for name in children {
            let srcChild = src.appendingPathComponent(name)
            let dstChild = dst.appendingPathComponent(name)
            switch try classifyMergeChild(name: name, srcChild: srcChild, dstChild: dstChild, vaultRoot: vaultRoot) {
            case .recurseIntoDirectory:
                try preflightMerge(from: srcChild, to: dstChild, vaultRoot: vaultRoot)
            case .moveDirectly, .dropSourceDSStore, .moveMarkdownUnique:
                continue
            }
        }
    }

    private static func executeMerge(
        from src: URL,
        to dst: URL,
        vaultRoot: URL,
        ledger: inout FolderMoveLedger
    ) throws {
        let fm = FileManager.default
        let children = try fm.contentsOfDirectory(atPath: src.path).sorted()
        let orderedChildren = children.filter { !itemExists(at: dst.appendingPathComponent($0)) }
            + children.filter { itemExists(at: dst.appendingPathComponent($0)) }
        for name in orderedChildren {
            let srcChild = src.appendingPathComponent(name)
            let dstChild = dst.appendingPathComponent(name)

            switch try classifyMergeChild(name: name, srcChild: srcChild, dstChild: dstChild, vaultRoot: vaultRoot) {
            case .moveDirectly:
                try fm.moveItem(at: srcChild, to: dstChild)
                ledger.movedEntries.append(.init(from: srcChild, to: dstChild))
            case .recurseIntoDirectory:
                try executeMerge(from: srcChild, to: dstChild, vaultRoot: vaultRoot, ledger: &ledger)
            case .dropSourceDSStore:
                // Finder metadata already exists in dst; drop source duplicate so src can be removed.
                try fm.removeItem(at: srcChild)
            case .moveMarkdownUnique:
                let uniqueDst = uniqueURL(for: dstChild, isDirectory: false)
                try fm.moveItem(at: srcChild, to: uniqueDst)
                ledger.movedEntries.append(.init(from: srcChild, to: uniqueDst))
                ledger.renamedFileCount += 1
            }
        }

        // Remove only if truly empty so concurrent files added mid-merge are never deleted.
        if rmdir(src.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOTEMPTY)
        }
        ledger.removedSourceDirectories.append(src)
    }

    private static func rollback(_ ledger: FolderMoveLedger) {
        let fm = FileManager.default
        for dir in ledger.removedSourceDirectories.reversed() where !itemExists(at: dir) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        for entry in ledger.movedEntries.reversed() where itemExists(at: entry.to) && !itemExists(at: entry.from) {
            let parent = entry.from.deletingLastPathComponent()
            if !itemExists(at: parent) {
                try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
            }
            try? fm.moveItem(at: entry.to, to: entry.from)
        }
        removeEmptyDirectories(ledger.createdDirectories.reversed())
    }

    private static func removeEmptyDirectories<S: Sequence>(_ dirs: S) where S.Element == URL {
        for dir in dirs {
            guard isRealDirectory(at: dir) else { continue }
            _ = rmdir(dir.path)
        }
    }
}
