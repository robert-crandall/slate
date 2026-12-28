import Darwin
import Foundation

struct FileIdentity: Hashable, Sendable {
    let systemNumber: Int
    let fileNumber: UInt64

    static func capture(at url: URL) -> FileIdentity? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let sys = attrs[.systemNumber] as? Int,
              let num = attrs[.systemFileNumber] as? UInt64 else {
            return nil
        }
        return FileIdentity(systemNumber: sys, fileNumber: num)
    }
}

enum NoteFile {
    enum SaveResult {
        case saved
        case conflict
        case unsupportedSwap
        case displaced(URL)
        case failedRecovery(URL, Error)
    }

    typealias Exchange = (URL, URL, Data) throws -> SaveResult

    enum SaveStep { case directoryOpened, beforeStaging, recoveryMoved }
    typealias SaveHook = (SaveStep) throws -> Void
    struct DirectoryChanged: LocalizedError {
        var errorDescription: String? { "Check the note folder's location and retry the save." }
    }

    // Resolve only the vault alias. Foundation can shorten /private/var back to /var.
    static func openDirectory(_ parent: URL, in vault: URL) throws -> (Int32, URL) {
        guard let physical = realpath(vault.path, nil) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { free(physical) }
        var location = URL(fileURLWithFileSystemRepresentation: physical, isDirectory: true, relativeTo: nil)
        let root = location.standardizedFileURL.path
        if parent != vault && parent.path != root {
            let prefix = root == "/" ? "/" : root + "/"
            guard parent.path.hasPrefix(prefix) else { throw FolderMoveError.invalidPath(parent.path) }
            location.appendPathComponent(String(parent.path.dropFirst(prefix.count)), isDirectory: true)
        }
        let fd = open(location.path, O_SEARCH | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        if fd < 0 && errno == ELOOP { throw DirectoryChanged() }
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return (fd, location)
    }

    static func checkDirectory(_ fd: Int32, at location: URL) throws {
        var pinned = stat(), current = stat()
        guard fstat(fd, &pinned) == 0,
              fstatat(AT_FDCWD, location.path, &current, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              pinned.st_dev == current.st_dev, pinned.st_ino == current.st_ino else { throw DirectoryChanged() }
    }

    // The leaf can become a symlink between checking its attributes and opening it.
    static func readBytes(_ url: URL) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        return try file.readToEnd() ?? Data()
    }

    static func read(_ url: URL) throws -> String {
        let bytes = try readBytes(url)
        // String(data:encoding:) can consume a UTF-8 BOM, changing the baseline.
        let text = String(decoding: bytes, as: UTF8.self)
        guard text.utf8.elementsEqual(bytes) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return text
    }

    private static func writePrivate(
        _ data: Data, to url: URL, preservingMode mode: mode_t? = nil, directory: Int32 = AT_FDCWD
    ) throws -> FileIdentity {
        let path = directory == AT_FDCWD ? url.path : url.lastPathComponent
        let fd = openat(directory, path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        // A new occupant of the path must never inherit this file's recovery status.
        var created = stat()
        do {
            try file.write(contentsOf: data)
            if let mode, fchmod(fd, mode) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard fstat(fd, &created) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            var current = stat()
            if fstat(fd, &created) == 0, fstatat(directory, path, &current, AT_SYMLINK_NOFOLLOW) == 0,
               created.st_dev == current.st_dev, created.st_ino == current.st_ino,
               unlinkat(directory, path, 0) != 0, errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try file.close()
            throw error
        }
        try file.close()
        return FileIdentity(systemNumber: Int(created.st_dev), fileNumber: created.st_ino)
    }

    static func create(
        _ data: Data, at desired: URL, reservedNames: Set<String> = [], directory: Int32 = AT_FDCWD,
        registerRecovery: ((FileIdentity) -> Void)? = nil
    ) throws -> URL {
        var reservedNames = reservedNames
        while true {
            let candidate = FolderMover.uniqueURL(for: desired, isDirectory: false, reservedNames: reservedNames)
            do {
                if registerRecovery != nil || directory != AT_FDCWD {
                    let identity = try writePrivate(data, to: candidate, directory: directory)
                    registerRecovery?(identity)
                } else {
                    try data.write(to: candidate, options: .withoutOverwriting)
                }
                return candidate
            } catch let error as POSIXError where error.code == .EEXIST {
                // A pinned directory may no longer be reachable at its original path.
                reservedNames.insert(candidate.lastPathComponent.lowercased())
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                continue
            }
        }
    }

    /// Compare against the bytes the caller edited, never against a refreshed index.
    static func save(
        _ data: Data, to url: URL, in vault: URL, expected: Data, recoveryIdentity: inout FileIdentity?,
        exchange: Exchange = NoteFile.exchange, hook: SaveHook? = nil
    ) throws -> SaveResult {
        let directory: Int32, parent: URL
        do {
            (directory, parent) = try openDirectory(url.deletingLastPathComponent(), in: vault)
        } catch let error as POSIXError where error.code == .ENOENT {
            return .conflict
        }
        defer { close(directory) }
        try hook?(.directoryOpened)
        // A missing or different note in a replacement folder isn't a conflict with this one.
        func conflict() throws -> SaveResult {
            try checkDirectory(directory, at: parent)
            return .conflict
        }
        let attributes: [FileAttributeKey: Any]
        let current: Data
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { return try conflict() }
            current = try readBytes(url)
        } catch let error as POSIXError where error.code == .ENOENT || error.code == .ELOOP {
            return try conflict()
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return try conflict()
        }
        try checkDirectory(directory, at: parent)
        if current == data { return .saved }
        guard current == expected else { return .conflict }

        let staged = url.deletingLastPathComponent().appendingPathComponent(".slate-save-\(UUID().uuidString)")
        let mode = (attributes[.posixPermissions] as? NSNumber)?.uint16Value
        try hook?(.beforeStaging)
        try checkDirectory(directory, at: parent)
        let stagedIdentity = try writePrivate(data, to: staged, preservingMode: mode, directory: directory)
        do {
            try checkDirectory(directory, at: parent)
            let result = try exchange(staged, url, expected)
            if recoveryIdentity != nil { recoveryIdentity = stagedIdentity }
            return result
        } catch {
            guard unlinkat(directory, staged.lastPathComponent, 0) == 0 || errno == ENOENT else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if (error as? POSIXError)?.code == .ENOENT { return .conflict }
            if (error as? POSIXError)?.code == .ENOTSUP {
                guard let identity = recoveryIdentity, FileIdentity.capture(at: url) == identity else {
                    return .unsupportedSwap
                }
                return try updateRecoveryCopy(data, at: url, expected: expected, identity: &recoveryIdentity, hook: hook)
            }
            throw error
        }
    }

    // Only for a copy Slate created. Keep the displaced file until exclusive
    // creation succeeds and we've checked what actually moved out of the way.
    private static func updateRecoveryCopy(
        _ data: Data, at url: URL, expected: Data, identity: inout FileIdentity?, hook: SaveHook?
    ) throws -> SaveResult {
        let backup = url.deletingLastPathComponent()
            .appendingPathComponent("Slate recovery \(UUID().uuidString).bak")
        try FileManager.default.moveItem(at: url, to: backup)
        do {
            try hook?(.recoveryMoved)
            guard FileIdentity.capture(at: backup) == identity else { throw POSIXError(.ESTALE) }
            identity = try writePrivate(data, to: url)
        } catch {
            guard renamex_np(backup.path, url.path, UInt32(RENAME_EXCL)) == 0 else {
                return .failedRecovery(backup, error)
            }
            throw error
        }
        guard FolderMover.isRegularFile(at: backup),
              (try? readBytes(backup)) == expected,
              unlink(backup.path) == 0 else { return .displaced(backup) }
        return .saved
    }

    static func exchange(_ staged: URL, with url: URL, expected: Data) throws -> SaveResult {
        // SWAP cannot recreate a deleted file. Its other half holds the actual
        // file we displaced, including a replacement racing the comparison.
        guard renamex_np(staged.path, url.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        // Never throw after a successful swap: the staged path now belongs to the other writer.
        guard FolderMover.isRegularFile(at: staged),
              (try? readBytes(staged)) == expected,
              unlink(staged.path) == 0 else {
            let recovery = url.deletingLastPathComponent()
                .appendingPathComponent("Slate recovery \(UUID().uuidString).md")
            return .displaced(renamex_np(staged.path, recovery.path, UInt32(RENAME_EXCL)) == 0 ? recovery : staged)
        }
        return .saved
    }
}
