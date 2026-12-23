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

    typealias Exchange = (URL, URL, Data, Int32) throws -> SaveResult

    enum SaveStep { case beforeStaging, recoveryMoved }
    typealias SaveHook = (SaveStep) throws -> Void

    private static func path(_ url: URL, in directory: Int32) -> String {
        directory == AT_FDCWD ? url.path : url.lastPathComponent
    }

    private static func regularFileIdentity(_ url: URL, in directory: Int32) -> FileIdentity? {
        var info = stat()
        guard fstatat(directory, path(url, in: directory), &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG else { return nil }
        return FileIdentity(systemNumber: Int(info.st_dev), fileNumber: info.st_ino)
    }

    // Only the vault root may be an alias. Open the entire validated suffix without following links.
    static func openDirectory(_ parent: URL, in vault: URL, hook: SaveHook?) throws -> Int32 {
        let root = vault.standardizedFileURL.resolvingSymlinksInPath()
        let flags = O_SEARCH | O_DIRECTORY | O_CLOEXEC
        try hook?(.beforeStaging)
        let fd = open(root.path, flags | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if parent == vault || parent.path == root.path { return fd }
        defer { close(fd) }
        let prefix = root.path == "/" ? "/" : root.path + "/"
        guard parent.path.hasPrefix(prefix) else { throw FolderMoveError.invalidPath(parent.path) }
        let folder = String(parent.path.dropFirst(prefix.count))
        let directory = openat(fd, folder, flags | O_NOFOLLOW_ANY)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return directory
    }

    private static func recoveryURL(_ url: URL, in directory: Int32) -> URL {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard directory != AT_FDCWD, fcntl(directory, F_GETPATH, &path) == 0 else { return url }
        return URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
            .appendingPathComponent(url.lastPathComponent)
    }

    // The leaf can become a symlink between checking its attributes and opening it.
    static func readBytes(_ url: URL, directory: Int32 = AT_FDCWD) throws -> Data {
        let fd = openat(directory, path(url, in: directory), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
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
        let path = path(url, in: directory)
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
                    if registerRecovery != nil, regularFileIdentity(candidate, in: AT_FDCWD) != identity {
                        throw POSIXError(.ESTALE)
                    }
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
        _ data: Data, to url: URL, in vault: URL, expected: Data, identity: inout FileIdentity?,
        isRecovery: Bool = false, exchange: Exchange = NoteFile.exchange, hook: SaveHook? = nil
    ) throws -> SaveResult {
        let attributes: [FileAttributeKey: Any]
        let current: Data
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { return .conflict }
            current = try readBytes(url)
        } catch let error as POSIXError where error.code == .ENOENT || error.code == .ELOOP {
            return .conflict
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .conflict
        }
        if current == data { return .saved }
        guard current == expected else { return .conflict }

        let parent = url.deletingLastPathComponent()
        let staged = parent.appendingPathComponent(".slate-save-\(UUID().uuidString)")
        let mode = (attributes[.posixPermissions] as? NSNumber)?.uint16Value
        let directory = try openDirectory(parent, in: vault, hook: hook)
        defer { close(directory) }
        var written = try writePrivate(data, to: staged, preservingMode: mode, directory: directory)
        let result: SaveResult
        do {
            result = try exchange(staged, url, expected, directory)
        } catch {
            guard unlinkat(directory, staged.lastPathComponent, 0) == 0 || errno == ENOENT else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if (error as? POSIXError)?.code == .ENOENT { return .conflict }
            guard (error as? POSIXError)?.code == .ENOTSUP else { throw error }
            guard isRecovery, let identity, regularFileIdentity(url, in: directory) == identity else {
                return .unsupportedSwap
            }
            written = identity
            result = try updateRecoveryCopy(
                data, at: url, expected: expected, identity: &written, directory: directory, hook: hook
            )
        }
        // Never run staging cleanup after exchange. The pinned folder may have moved with our write.
        switch result {
        case .saved, .displaced:
            guard regularFileIdentity(url, in: AT_FDCWD) == written else {
                if case .displaced(let backup) = result { return .failedRecovery(backup, POSIXError(.ESTALE)) }
                throw POSIXError(.ESTALE)
            }
            identity = written
        default: break
        }
        return result
    }

    // Only for a copy Slate created. Keep the displaced file until exclusive
    // creation succeeds and we've checked what actually moved out of the way.
    private static func updateRecoveryCopy(
        _ data: Data, at url: URL, expected: Data, identity: inout FileIdentity, directory: Int32, hook: SaveHook?
    ) throws -> SaveResult {
        let backup = url.deletingLastPathComponent()
            .appendingPathComponent("Slate recovery \(UUID().uuidString).bak")
        let name = url.lastPathComponent
        let backupName = backup.lastPathComponent
        guard renameatx_np(directory, name, directory, backupName, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        do {
            try hook?(.recoveryMoved)
            guard regularFileIdentity(backup, in: directory) == identity else { throw POSIXError(.ESTALE) }
            identity = try writePrivate(data, to: url, directory: directory)
        } catch {
            guard renameatx_np(directory, backupName, directory, name, UInt32(RENAME_EXCL)) == 0 else {
                return .failedRecovery(recoveryURL(backup, in: directory), error)
            }
            throw error
        }
        guard regularFileIdentity(backup, in: directory) != nil,
              (try? readBytes(backup, directory: directory)) == expected,
              unlinkat(directory, backupName, 0) == 0 else { return .displaced(recoveryURL(backup, in: directory)) }
        return .saved
    }

    static func exchange(
        _ staged: URL, with url: URL, expected: Data, directory: Int32 = AT_FDCWD
    ) throws -> SaveResult {
        let source = path(staged, in: directory)
        let destination = path(url, in: directory)
        // SWAP cannot recreate a deleted file. Its other half holds the actual
        // file we displaced, including a replacement racing the comparison.
        guard renameatx_np(directory, source, directory, destination, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        // Never throw after a successful swap: the staged path now belongs to the other writer.
        guard regularFileIdentity(staged, in: directory) != nil,
              (try? readBytes(staged, directory: directory)) == expected,
              unlinkat(directory, source, 0) == 0 else {
            let recovery = url.deletingLastPathComponent()
                .appendingPathComponent("Slate recovery \(UUID().uuidString).md")
            let target = path(recovery, in: directory)
            let backup = renameatx_np(directory, source, directory, target, UInt32(RENAME_EXCL)) == 0 ? recovery : staged
            return .displaced(recoveryURL(backup, in: directory))
        }
        return .saved
    }
}
