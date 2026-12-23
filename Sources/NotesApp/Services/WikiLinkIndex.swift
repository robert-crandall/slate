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
    private(set) var suggestions: [Suggestion] = []

    init(_ notes: [NoteItem] = []) {
        var ambiguous = Set<String>()
        for note in notes {
            paths[note.id.lowercased()] = note.id
            if note.isArchived {
                let key = note.title.lowercased()
                if archivedTitles[key] == nil { archivedTitles[key] = note.id }
                continue
            }
            for suffix in Self.suffixes(of: note) {
                let key = suffix.lowercased()
                if destinations.updateValue(note.id, forKey: key) != nil {
                    ambiguous.insert(key)
                }
            }
        }
        for key in ambiguous { destinations.removeValue(forKey: key) }
        for note in notes where !note.isArchived {
            for suffix in Self.suffixes(of: note) {
                let target = suffix.lowercased().hasSuffix(".md") ? suffix + ".md" : suffix
                guard !target.contains(where: { "[]|#\\".contains($0) || $0.isNewline }),
                      resolve(target) == note.id else { continue }
                suggestions.append(Suggestion(title: note.title, path: note.id, target: target))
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

    private static func suffixes(of note: NoteItem) -> [String] {
        var suffix = note.title
        var result = [suffix]
        for folder in note.folderPath.split(separator: "/").reversed() {
            suffix = "\(folder)/\(suffix)"
            result.append(suffix)
        }
        return result
    }

    func resolve(_ target: String) -> String? {
        let key = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Both spellings of an exact vault path beat another note's suffix.
        if let path = paths[key] ?? paths[key + ".md"] { return path }
        let stem = Self.stem(key)
        return destinations[stem] ?? destinations[key] ?? archivedTitles[stem] ?? archivedTitles[key]
    }

    func links(to id: String, in content: String) -> Bool {
        guard content.contains("[[") else { return false }
        let link = #/\[\[((?:\\[^\[\r\n]|[^\[\]\\\r\n])+)\]\]/#
        return content.matches(of: link).contains { match in
            let escapes = content[..<match.range.lowerBound].reversed().prefix { $0 == "\\" }
            guard escapes.count.isMultiple(of: 2) else { return false }
            let value = match.1
            let separator = value.firstRange(of: #/\\?\||#/#)
            return resolve(String(value[..<(separator?.lowerBound ?? value.endIndex)])) == id
        }
    }
}
