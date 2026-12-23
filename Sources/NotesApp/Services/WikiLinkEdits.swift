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
    var identities: [String: FileIdentity] = [:]
    var moves: [String: String] = [:]
    var unchanged: [String: [String: Int]] = [:]
    var skipped = 0

    var suffix: String {
        skipped == 0 ? "" : " · \(skipped) link\(skipped == 1 ? "" : "s") skipped"
    }

    private struct Link: Decodable {
        let from, to, start: Int
        let target: String
        let embed: Bool

        var trimmed: String { target.trimmingCharacters(in: .whitespaces) }

        var range: NSRange {
            let value = trimmed
            let offset = (target as NSString).range(of: value, options: .literal).location
            return NSRange(location: start + offset, length: value.utf16.count)
        }

        var key: String { (embed ? "!" : "") + "[[" + trimmed }

        func context(in source: NSString) -> String {
            let line = source.lineRange(for: range)
            let start = max(line.location, from - 40)
            let end = min(NSMaxRange(line), to + 40)
            return "\(from - start):" + source.substring(with: NSRange(location: start, length: end - start))
                .trimmingCharacters(in: .newlines)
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
        if let undo {
            let edits: [Edit] = try Self.match(undo, in: source).compactMap { edit in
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

    // Alias, heading and Unicode normalization edits don't change the sequence
    // of destinations. A retargeted link can keep the same per-target count.
    @MainActor static func match(_ receipt: Receipt, in source: String, replayingHistory: Bool = false) throws -> [Edit] {
        if source.utf8.elementsEqual(receipt.written.utf8) { return receipt.inverse }
        let original = try links(in: receipt.written)
        let live = try links(in: source)
        let old = receipt.written as NSString
        let current = source as NSString
        let edits = Dictionary(uniqueKeysWithValues: receipt.inverse.map { ($0.range.location, $0) })
        let sameTargets = original.elementsEqual(live, by: { $0.key == $1.key })
        let candidates = Dictionary(grouping: live.indices, by: { live[$0].key })
        var result: [Edit] = []
        for (key, prior) in Dictionary(grouping: original.indices, by: { original[$0].key }) {
            guard let possible = candidates[key] else { continue }
            // When only some occurrences changed, order alone can't tell
            // them apart after the user rearranges paragraphs.
            let changes = prior.compactMap { edits[original[$0].range.location] }
            guard !changes.isEmpty else { continue }
            let aligned = (sameTargets || replayingHistory) && changes.count == prior.count && possible.count == prior.count
            let contexts = aligned ? [:] : Dictionary(grouping: possible, by: { live[$0].context(in: current) })
            let anchors = aligned ? [:] : Dictionary(grouping: prior, by: { original[$0].context(in: old) })
            for (offset, i) in prior.enumerated() {
                guard let edit = edits[original[i].range.location] else { continue }
                let j: Int
                if aligned {
                    j = possible[offset]
                } else {
                    let context = original[i].context(in: old)
                    guard anchors[context]?.count == 1, let matches = contexts[context], matches.count == 1,
                          sameTargets || original.count != live.count || matches[0] == i else { continue }
                    j = matches[0]
                }
                result.append(Edit(range: live[j].range, text: edit.text, destination: edit.destination))
            }
        }
        return result.sorted { $0.range.location < $1.range.location }
    }
}
