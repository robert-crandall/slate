import Foundation

/// Built once per vault scan. Content-only saves keep the same paths.
final class WikiLinkIndex {
    struct Suggestion: Equatable {
        let title: String
        let path: String
        let target: String
    }

    private var destinations: [String: String] = [:]
    private(set) var suggestions: [Suggestion] = []

    init(_ notes: [NoteItem] = []) {
        var ambiguous = Set<String>()
        for note in notes where !note.isArchived {
            for suffix in Self.suffixes(of: note) {
                let key = suffix.lowercased()
                if destinations.updateValue(note.id, forKey: key) != nil {
                    ambiguous.insert(key)
                }
            }
        }
        for key in ambiguous { destinations.removeValue(forKey: key) }
        // A vault-relative path always wins, even when it's another note's suffix.
        for note in notes {
            destinations[Self.stem(note.id).lowercased()] = note.id
        }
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
        for archived in [false, true] {
            for note in notes where note.isArchived == archived {
                let key = note.title.lowercased()
                if destinations[key] == nil { destinations[key] = note.id }
            }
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
        return destinations[Self.stem(key)] ?? destinations[key]
    }

    func links(to id: String, in content: String) -> Bool {
        guard content.contains("[[") else { return false }
        let link = #/\[\[([^\[\]\r\n#|]+?)(?:(?:#|\\?\|)(?:\\[^\[\r\n]|[^\[\]\\\r\n])*)?\]\]/#
        return content.matches(of: link).contains { match in
            let escapes = content[..<match.range.lowerBound].reversed().prefix { $0 == "\\" }
            return escapes.count.isMultiple(of: 2) && resolve(String(match.1)) == id
        }
    }
}
