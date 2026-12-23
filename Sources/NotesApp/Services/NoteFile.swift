import Darwin
import Foundation

enum NoteFile {
    enum SaveResult {
        case saved
        case conflict
        case unsupportedSwap
        case displaced(URL)
    }

    typealias Exchange = (URL, URL, Data) throws -> SaveResult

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

    private static func writePrivate(_ data: Data, to url: URL, preservingMode mode: mode_t? = nil) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            if let mode, fchmod(fd, mode) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            var created = stat(), current = stat()
            if fstat(fd, &created) == 0, lstat(url.path, &current) == 0,
               created.st_dev == current.st_dev, created.st_ino == current.st_ino,
               unlink(url.path) != 0, errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try file.close()
            throw error
        }
        try file.close()
    }

    static func create(
        _ data: Data, at desired: URL, reservedNames: Set<String> = [], isRecoveryCopy: Bool = false
    ) throws -> URL {
        while true {
            let candidate = FolderMover.uniqueURL(for: desired, isDirectory: false, reservedNames: reservedNames)
            do {
                if isRecoveryCopy {
                    try writePrivate(data, to: candidate)
                } else {
                    try data.write(to: candidate, options: .withoutOverwriting)
                }
                return candidate
            } catch let error as POSIXError where error.code == .EEXIST {
                continue
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                continue
            }
        }
    }

    /// Compare against the bytes the caller edited, never against a refreshed index.
    static func save(
        _ data: Data, to url: URL, expected: Data, isRecoveryCopy: Bool = false,
        exchange: Exchange = NoteFile.exchange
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

        let staged = url.deletingLastPathComponent().appendingPathComponent(".slate-save-\(UUID().uuidString)")
        let mode = (attributes[.posixPermissions] as? NSNumber)?.uint16Value
        try writePrivate(data, to: staged, preservingMode: mode)
        do {
            return try exchange(staged, url, expected)
        } catch {
            guard unlink(staged.path) == 0 || errno == ENOENT else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if (error as? POSIXError)?.code == .ENOENT { return .conflict }
            if (error as? POSIXError)?.code == .ENOTSUP {
                guard isRecoveryCopy else { return .unsupportedSwap }
                return try updateRecoveryCopy(data, at: url, expected: expected)
            }
            throw error
        }
    }

    // Only for a copy Slate created. Keep the displaced file until exclusive
    // creation succeeds and we've checked what actually moved out of the way.
    private static func updateRecoveryCopy(_ data: Data, at url: URL, expected: Data) throws -> SaveResult {
        let backup = url.deletingLastPathComponent()
            .appendingPathComponent("Slate recovery \(UUID().uuidString).bak")
        try FileManager.default.moveItem(at: url, to: backup)
        do {
            try writePrivate(data, to: url)
        } catch {
            throw NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteUnknown.rawValue, userInfo: [
                NSLocalizedDescriptionKey: "\(error.localizedDescription) Previous version kept at \(backup.path).",
                NSUnderlyingErrorKey: error
            ])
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
