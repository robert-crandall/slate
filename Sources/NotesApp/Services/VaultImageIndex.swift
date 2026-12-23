import Foundation

struct VaultImageIndex: Equatable {
    static let mimeTypes = [
        "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg",
        "gif": "image/gif", "webp": "image/webp", "svg": "image/svg+xml"
    ]

    private let caseSensitive: Bool
    private var paths: [String: [String: Date]] = [:]

    init(caseSensitive: Bool = true) {
        self.caseSensitive = caseSensitive
    }

    private func key(_ path: String) -> String {
        caseSensitive ? path : path.lowercased()
    }

    // Note navigation looks up an exact ID. Assets are opened by the filesystem.
    func markdownKey(_ path: String) -> String {
        path.lowercased().hasSuffix(".md") ? path : key(path)
    }

    mutating func add(_ path: String, modified: Date) {
        paths[key((path as NSString).lastPathComponent), default: [:]][path] = modified
    }

    func remapping(_ moves: [String: String]) -> Self {
        var result = Self(caseSensitive: caseSensitive)
        for names in paths.values {
            for (path, modified) in names {
                result.add(moves[path] ?? path, modified: modified)
            }
        }
        return result
    }

    func resolve(_ target: String, from note: String) -> String? {
        guard !target.hasPrefix("/"), !target.contains(":"), !target.contains("\\"),
              let names = paths[key((target as NSString).lastPathComponent)] else { return nil }
        for base in [note, ""] {
            guard let candidate = Self.relativePath(target, from: base) else { continue }
            if let match = names.keys.first(where: { key($0) == key(candidate) }) { return match }
        }
        guard !target.contains("/"), names.count == 1 else { return nil }
        return names.keys.first
    }

    static func relativePath(_ target: String, from note: String = "") -> String? {
        var parts = Array(note.split(separator: "/").dropLast())
        for part in target.split(separator: "/") where part != "." {
            if part == ".." {
                guard parts.popLast() != nil else { return nil }
            } else {
                parts.append(part)
            }
        }
        return parts.joined(separator: "/")
    }
}
