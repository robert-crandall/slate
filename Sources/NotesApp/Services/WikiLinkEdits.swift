import Foundation
import JavaScriptCore

struct WikiLinkEdits {
    struct Edit {
        let range: NSRange
        let text: String
        let destination: String
    }

    struct Receipt {
        let written: String
        let inverse: [Edit]
    }

    var files: [String: Receipt] = [:]
    var untouched: [String: String] = [:]
    var failed = Set<String>()
    var moves: [String: String] = [:]
    var unchanged: [String: [String: Int]] = [:]
    var skipped = 0

    var suffix: String {
        skipped == 0 ? "" : " · \(skipped) link\(skipped == 1 ? "" : "s") skipped"
    }

    private struct Link: Decodable {
        let start: Int
        let target: String
        let embed: Bool

        var trimmed: String { target.trimmingCharacters(in: .whitespaces) }

        var range: NSRange {
            let value = trimmed
            let offset = (target as NSString).range(of: value, options: .literal).location
            return NSRange(location: start + offset, length: value.utf16.count)
        }
    }

    @MainActor private static let parser: JSValue? = {
        guard let context = JSContext(),
              let script = Bundle.module.url(forResource: "wiki-ranges", withExtension: "js", subdirectory: "EditorBundle"),
              let code = try? String(contentsOf: script, encoding: .utf8) else { return nil }
        context.evaluateScript(code)
        return context.objectForKeyedSubscript("wikiRanges")
    }()

    @MainActor private static func links(in source: String) throws -> [Link] {
        guard source.contains("[[") else { return [] }
        guard let result = parser?.call(withArguments: [source]), result.isString,
              let json = result.toString() else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode([Link].self, from: Data(json.utf8))
    }

    @MainActor
    mutating func plan(
        _ source: String, before: WikiLinkIndex, after: WikiLinkIndex,
        undo: Receipt?
    ) throws -> [Edit] {
        // Exact inverses are valid only for the bytes we wrote. For later
        // edits, resolve the current Markdown as a move in reverse.
        if let undo, source.utf8.elementsEqual(undo.written.utf8) {
            let edits: [Edit] = undo.inverse.compactMap { edit in
                guard let destination = moves[edit.destination] else { return nil }
                let replacement = after.resolve(edit.text) == destination
                    ? edit.text : after.replacement(for: destination, embed: true)
                guard let replacement else { return nil }
                return Edit(range: edit.range, text: replacement, destination: destination)
            }
            skipped += undo.inverse.count - edits.count
            return edits
        }
        return try Self.links(in: source).compactMap { link in
            let target = link.trimmed
            guard !link.embed || !WikiLinkIndex.isImage(target),
                  let old = before.resolve(target, strict: true), let destination = moves[old] else { return nil }
            if after.resolve(target) == destination {
                unchanged[destination, default: [:]][target, default: 0] += 1
                return nil
            }
            guard let replacement = after.replacement(for: destination, embed: link.embed) else {
                skipped += 1
                return nil
            }
            return Edit(range: link.range, text: replacement, destination: destination)
        }
    }

    static func apply(_ edits: [Edit], to source: String) -> Receipt {
        let output = NSMutableString(string: source)
        var delta = 0
        let inverse = edits.map { edit in
            let range = NSRange(location: edit.range.location + delta, length: edit.text.utf16.count)
            let old = (source as NSString).substring(with: edit.range)
            delta += range.length - edit.range.length
            return Edit(range: range, text: old, destination: edit.destination)
        }
        for edit in edits.reversed() { output.replaceCharacters(in: edit.range, with: edit.text) }
        return Receipt(written: output as String, inverse: inverse)
    }
}
