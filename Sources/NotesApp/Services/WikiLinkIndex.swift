import Foundation

/// Built once per vault scan. Content-only saves keep the same paths.
final class WikiLinkIndex {
    struct Suggestion: Equatable {
        let title: String
        let path: String
        let target: String
    }

    private var paths: [String: String] = [:]
    private var destinations: [String: String] = [:]
    private var archivedTitles: [String: String] = [:]
    private var ambiguousPaths = Set<String>()
    private var ambiguous = Set<String>()
    private var ambiguousArchive = Set<String>()
    private var targets: [String: String] = [:]
    private(set) var suggestions: [Suggestion] = []

    init(_ notes: [NoteItem] = [], previousPaths: [String: String] = [:], unreadable: [String] = []) {
        for current in notes.map(\.id) + unreadable {
            let id = previousPaths[current] ?? current
            let path = id.lowercased()
            if paths.updateValue(id, forKey: path) != nil { ambiguousPaths.insert(path) }
            let suffixes = Self.suffixes(of: id)
            if id.hasPrefix("_archive/") {
                let key = suffixes[0].lowercased()
                if archivedTitles[key] == nil { archivedTitles[key] = id }
                else { ambiguousArchive.insert(key) }
                continue
            }
            for suffix in suffixes {
                let key = suffix.lowercased()
                if destinations.updateValue(id, forKey: key) != nil {
                    ambiguous.insert(key)
                }
            }
        }
        for key in ambiguous { destinations.removeValue(forKey: key) }
        guard previousPaths.isEmpty else { return }
        for note in notes where !note.isArchived {
            for suffix in Self.suffixes(of: note.id) {
                let target = suffix.lowercased().hasSuffix(".md") ? suffix + ".md" : suffix
                guard Self.canWrite(target), resolve(target, strict: true) == note.id else { continue }
                suggestions.append(Suggestion(title: note.title, path: note.id, target: target))
                targets[note.id] = target
                break
            }
        }
        // Keep legacy bare links working, but never suggest an ambiguous shorthand.
        for note in notes where !note.isArchived {
            let key = note.title.lowercased()
            if destinations[key] == nil { destinations[key] = note.id }
        }
    }

    private static func stem(_ path: String) -> String {
        path.lowercased().hasSuffix(".md") ? String(path.dropLast(3)) : path
    }

    private static func suffixes(of id: String) -> [String] {
        let path = id as NSString
        var suffix = (path.lastPathComponent as NSString).deletingPathExtension
        var result = [suffix]
        for folder in path.deletingLastPathComponent.split(separator: "/").reversed() {
            suffix = "\(folder)/\(suffix)"
            result.append(suffix)
        }
        return result
    }

    private static func canWrite(_ target: String) -> Bool {
        !target.contains(where: { "[]|#\\".contains($0) || $0.isNewline })
    }

    func replacement(for id: String, embed: Bool) -> String? {
        var target = targets[id] ?? id
        if embed && Self.isImage(target) { target = id }
        guard Self.canWrite(target), resolve(target, strict: true) == id else { return nil }
        return target
    }

    static func isImage(_ target: String) -> Bool {
        VaultImageIndex.mimeTypes[(target as NSString).pathExtension.lowercased()] != nil
    }

    func resolve(_ target: String, strict: Bool = false) -> String? {
        let key = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Both spellings of an exact vault path beat another note's suffix.
        for exact in [key, key + ".md"] {
            if strict && ambiguousPaths.contains(exact) { return nil }
            if let path = paths[exact] { return path }
        }
        let stem = Self.stem(key)
        for candidate in [stem, key] {
            if strict && ambiguous.contains(candidate) { return nil }
            if let path = destinations[candidate] { return path }
        }
        for candidate in [stem, key] {
            if strict && ambiguousArchive.contains(candidate) { return nil }
            if let path = archivedTitles[candidate] { return path }
        }
        return nil
    }

    func links(to id: String, in content: String) -> Bool {
        containsLink(in: content) { $0 == id }
    }

    func containsLink(in content: String, matching matches: (String) -> Bool) -> Bool {
        guard content.contains("[[") else { return false }
        let link = #/\[\[((?:\\[^\[\r\n]|[^\[\]\\\r\n])+)\]\]/#
        return content.matches(of: link).contains { match in
            let escapes = content[..<match.range.lowerBound].reversed().prefix { $0 == "\\" }
            guard escapes.count.isMultiple(of: 2) else { return false }
            let value = match.1
            let separator = value.firstRange(of: #/\\?\||#/#)
            guard let id = resolve(String(value[..<(separator?.lowerBound ?? value.endIndex)])) else { return false }
            return matches(id)
        }
    }
}
