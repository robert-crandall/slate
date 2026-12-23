import Foundation

struct VaultImageIndex: Equatable {
    static let mimeTypes = [
        "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg",
        "gif": "image/gif", "webp": "image/webp", "svg": "image/svg+xml"
    ]

    private var paths: [String: [String: Date]] = [:]

    mutating func add(_ path: String, modified: Date) {
        paths[(path as NSString).lastPathComponent, default: [:]][path] = modified
    }

    func resolve(_ target: String, from note: String) -> String? {
        guard !target.hasPrefix("/"), !target.contains(":"), !target.contains("\\"),
              let names = paths[(target as NSString).lastPathComponent] else { return nil }
        if let local = Self.relativePath(target, from: note), names[local] != nil { return local }
        if names[target] != nil { return target }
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
