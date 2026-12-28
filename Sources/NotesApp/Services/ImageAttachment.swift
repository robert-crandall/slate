import Darwin
import Foundation

enum ImageAttachment: Sendable {
    case file(URL)
    case upload(name: String?, base64: String)

    private enum Input {
        case existing(String)
        case copy(String, Data)
    }

    static func save(_ images: [Self], for note: String, in vault: URL) async throws -> [String] {
        let root = vault.standardizedFileURL.resolvingSymlinksInPath()
        let noteURL = try FolderMover.validateExistingAncestors(
            of: root.appendingPathComponent(note), inside: root, forIndexedNote: true
        )
        guard FolderMover.isRegularFile(at: noteURL) else { throw FolderMoveError.sourceNotRegularFile(note) }
        let noteFolder = noteURL.deletingLastPathComponent()
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"

        func read(_ image: Self) throws -> Input {
            try autoreleasepool {
                switch image {
                case .file(let url):
                    let source = url.standardizedFileURL.resolvingSymlinksInPath()
                    guard url.isFileURL, FolderMover.isRegularFile(at: source) else {
                        throw CocoaError(.fileReadNoSuchFile)
                    }
                    try validateName(url.lastPathComponent)
                    let data = try NoteFile.readBytes(source)
                    guard !data.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                    if source.path.hasPrefix(prefix) {
                        try validateName(source.lastPathComponent)
                        return .existing(try link(to: source, from: noteFolder))
                    }
                    return .copy(url.lastPathComponent, data)
                case .upload(let filename, let base64):
                    let name = filename ?? screenshotName()
                    try validateName(name)
                    guard let decoded = Data(base64Encoded: base64), !decoded.isEmpty else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    return .copy(name, decoded)
                }
            }
        }

        // Check the batch before creating anything, without retaining every image's bytes.
        if images.count > 1 {
            for image in images { _ = try read(image) }
        }
        return try images.map { image in
            switch try read(image) {
            case .existing(let path):
                return path
            case .copy(let name, let data):
                // A folder can move while we read the next file. Reopen it from the vault for each write.
                let (folder, handle) = try attachmentFolder(root: root, note: note)
                let saved = try withExtendedLifetime(handle) {
                    try NoteFile.create(data, at: folder.appendingPathComponent(name), directory: handle.fileDescriptor)
                }
                return try link(to: saved, from: noteFolder)
            }
        }
    }

    private static func validateName(_ name: String) throws {
        guard !name.unicodeScalars.contains("/"), !name.contains("\0"), !name.contains("\\"),
              VaultImageIndex.mimeTypes[(name as NSString).pathExtension.lowercased()] != nil else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
    }

    private static func screenshotName() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMddHHmmss"
        return "Pasted image \(formatter.string(from: Date())).png"
    }

    private struct Settings: Decodable {
        let attachmentFolderPath: String?
    }

    private static func attachmentFolder(root: URL, note: String) throws -> (URL, FileHandle) {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
        // Foundation may shorten /private/var back to /var, which is itself a symlink.
        let canonical = try root.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath ?? root.path
        let fd = open(canonical, flags)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var directory = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let settings = openat(fd, ".obsidian/app.json", O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        var path = "./"
        if settings >= 0 {
            let file = FileHandle(fileDescriptor: settings, closeOnDealloc: true)
            let bytes = try file.readToEnd() ?? Data()
            if let configured = try JSONDecoder().decode(Settings.self, from: bytes).attachmentFolderPath,
               !configured.isEmpty {
                path = configured
            }
        } else if errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let adjacent = path.hasPrefix("./")
        let parent = adjacent ? Array(note.split(separator: "/").dropLast()) : []
        var parts = parent
        if path != "/" {
            guard !path.hasPrefix("/"), !path.contains("\0"), !path.contains("\\") else {
                throw FolderMoveError.invalidPath(path)
            }
            parts += path.dropFirst(adjacent ? 2 : 0).split(separator: "/")
        }
        let base = parent.isEmpty ? root : root.appendingPathComponent(parent.joined(separator: "/"))
        let folder = try FolderMover.validateNoteDestinationFolder(
            parts.dropFirst(parent.count).joined(separator: "/"), in: base
        )
        // Pin each parent before creating its child. A symlink swap must not redirect a write.
        for (index, part) in parts.enumerated() {
            let name = String(part)
            guard name != ".", name != "..", !name.unicodeScalars.contains("/") else { throw FolderMoveError.invalidPath(path) }
            if index >= parent.count, mkdirat(directory.fileDescriptor, name, 0o755) != 0, errno != EEXIST {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let child = openat(directory.fileDescriptor, name, flags)
            guard child >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            directory = FileHandle(fileDescriptor: child, closeOnDealloc: true)
        }
        return (folder, directory)
    }

    private static func link(to image: URL, from folder: URL) throws -> String {
        let base = folder.pathComponents
        let target = image.pathComponents
        let common = zip(base, target).prefix(while: ==).count
        let path = Array(repeating: "..", count: base.count - common) + target.dropFirst(common)
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")
        guard let encoded = path.joined(separator: "/").addingPercentEncoding(withAllowedCharacters: allowed) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        return encoded
    }
}
