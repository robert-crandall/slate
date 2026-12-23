import Foundation
import JavaScriptCore

struct WikiLinkEdits {
    struct Index {
        let notes: WikiLinkIndex
        let images: VaultImageIndex
    }

    struct Edit {
        let range: NSRange
        let text: String
        let destination: String
        fileprivate let link: Link
    }

    struct Receipt {
        let written: String
        let planned: [Edit]
        let changedCount: Int
    }

    var files: [String: Receipt] = [:]
    var failed = Set<String>()
    var moves: [String: String] = [:]
    var unchanged: [String: [String: Int]] = [:]
    var skipped = 0

    var suffix: String {
        skipped == 0 ? "" : " · \(skipped) link\(skipped == 1 ? "" : "s") skipped"
    }

    func isCandidate(_ source: String, moved: Bool, before: Index, roots: Set<String>, movingImages: Bool) -> Bool {
        guard source.contains("]") else { return false }
        // A moving image can shadow a stationary embed's vault-root fallback.
        if (moved || movingImages) && source.contains("![[") { return true }
        if before.notes.containsLink(in: source, matching: { moves[$0] != nil }) { return true }
        guard source.contains("](") || source.contains("]:") else { return false }
        // From outside a moved subtree its old root must occur in the path,
        // unless Markdown or URL escapes hide it from a literal search.
        // For large merges, parse once rather than searching once per moved child.
        if moved || roots.count > 32 { return true }
        let folded = source.lowercased()
        if roots.contains(where: { folded.contains($0) }) { return true }
        guard source.contains("%") || source.contains("&") || source.contains("\\") else { return false }
        // Prose percentages and web query strings aren't escaped local destinations.
        return folded.contains(#/\][(:]\h*+(?:\R|<?+(?![a-z][a-z0-9+.\-]*:|//).*?(?:%[0-9a-f]{2}|&[#a-z]|\\))/#)
    }

    fileprivate struct Link: Decodable {
        enum Kind: String, Decodable { case wiki, embed, markdown }

        let start: Int
        let raw: String
        let target: String
        let kind: Kind
        let angle: Bool?

        var isImage: Bool { kind == .embed && WikiLinkIndex.isImage(target) }
        var isWikiNote: Bool { kind != .markdown && !isImage }
        var path: String { target.removingPercentEncoding ?? target }

        func key(_ id: String, in index: Index) -> String {
            isWikiNote ? id : index.images.markdownKey(id)
        }

        func resolve(in index: Index, from note: String, strict: Bool = false) -> String? {
            if isWikiNote { return index.notes.resolve(target, strict: strict) }
            if isImage { return index.images.resolve(target, from: note).map(index.images.markdownKey) }
            let path = self.path
            guard !path.hasSuffix("/"), !path.hasPrefix("//"), !path.contains("\\") else { return nil }
            return VaultImageIndex.relativePath(path, from: path.hasPrefix("/") ? "" : note).map(index.images.markdownKey)
        }

        func replacement(for destination: String, in index: Index, from note: String) -> String? {
            if isWikiNote { return index.notes.replacement(for: destination, embed: kind == .embed) }
            let base = note.split(separator: "/").dropLast()
            let parts = destination.split(separator: "/")
            let common = zip(base, parts.dropLast()).prefix(while: ==).count
            let relative = Array(repeating: "..", count: base.count - common) + parts.dropFirst(common).map(String.init)
            if isImage {
                let candidate = relative.joined(separator: "/")
                guard WikiLinkIndex.canWrite(candidate),
                      index.images.resolve(candidate, from: note) == destination else { return nil }
                return candidate
            }
            let absolute = path.hasPrefix("/")
            let components = absolute ? parts.map(String.init) : relative
            let prefix = absolute ? "/" : (raw.hasPrefix("./") && components.first != ".." ? "./" : "")
            return encoded(components, prefix: prefix)
        }

        private func encoded(_ components: [String], prefix: String) -> String? {
            // An open parenthesis balanced by the untouched suffix would detach a title.
            guard angle == true || Self.balanced(raw[...]) else { return nil }
            // Keep original escapes in unchanged path components, including
            // backslash-escaped parentheses and the author's percent escapes.
            let original = path.split(separator: "/", omittingEmptySubsequences: false)
            let spelling = raw.split(separator: "/", omittingEmptySubsequences: false)
            // One literal percent disables decoding of the entire new path.
            let reuse = original.count == spelling.count && target.removingPercentEncoding != nil && !raw.contains("\\/")
            let literal = angle == true && !raw.contains("%20")
            var allowed = CharacterSet.urlPathAllowed
            allowed.remove(charactersIn: "%&:()")
            if literal { allowed.insert(charactersIn: " ()") }
            let escapeUnicode = raw.contains(#/%[CcDdEeFf][0-9a-fA-F]/#)
            var result = [String]()
            for (i, part) in components.enumerated() {
                let suffix = original.count - (components.count - i)
                if reuse, !(i == 0 && prefix.isEmpty && (part.contains(":") || part.hasPrefix("<"))),
                   let match = [suffix, i].first(where: { original.indices.contains($0) && original[$0] == part }),
                   angle == true || Self.balanced(spelling[match]) {
                    result.append(String(spelling[match]))
                } else {
                    var encoded = ""
                    for scalar in part.unicodeScalars {
                        if !scalar.isASCII && !escapeUnicode && !CharacterSet.whitespacesAndNewlines.contains(scalar) {
                            encoded.unicodeScalars.append(scalar)
                        } else {
                            guard let escaped = String(scalar).addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
                            encoded += escaped
                        }
                    }
                    result.append(encoded)
                }
            }
            return prefix + result.joined(separator: "/")
        }

        // A parenthesis in a removed folder may have balanced one in the filename.
        private static func balanced(_ part: Substring) -> Bool {
            var depth = 0
            var scalars = part.unicodeScalars.makeIterator()
            while let scalar = scalars.next() {
                switch scalar {
                case "\\": _ = scalars.next()
                case "(": depth += 1
                case ")":
                    guard depth > 0 else { return false }
                    depth -= 1
                default: break
                }
            }
            return depth == 0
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
        guard source.contains("]") else { return [] }
        guard let result = parser?.call(withArguments: [source]), result.isString,
              let json = result.toString() else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode([Link].self, from: Data(json.utf8))
    }

    @MainActor
    mutating func plan(
        _ source: String, from priorID: String, to id: String,
        before: Index, after: Index, destinations: [String: String], undo: Receipt?
    ) throws -> [Edit] {
        // Exact inverses are valid only for the bytes we wrote. For later
        // edits, resolve the current Markdown as a move in reverse.
        if let undo, source.utf8.elementsEqual(undo.written.utf8) {
            var edits: [Edit] = []
            var delta = 0
            for edit in undo.planned {
                let link = edit.link
                let range = NSRange(location: edit.range.location + delta, length: edit.text.utf16.count)
                delta += range.length - edit.range.length
                let old = link.key(edit.destination, in: before)
                let destination = link.isWikiNote ? moves[old] : destinations[old]
                guard let destination else {
                    skipped += 1
                    continue
                }
                let replacement = link.resolve(in: after, from: id) == link.key(destination, in: after)
                    ? link.raw : link.replacement(for: destination, in: after, from: id)
                guard let replacement else {
                    skipped += 1
                    continue
                }
                edits.append(Edit(range: range, text: replacement, destination: destination, link: link))
            }
            return edits
        }
        let edits: [Edit] = try Self.links(in: source).compactMap { link in
            guard let old = link.resolve(in: before, from: priorID, strict: true),
                  let destination = link.isWikiNote ? moves[old] : destinations[old] else { return nil }
            let range = NSRange(location: link.start, length: link.raw.utf16.count)
            let destinationKey = link.key(destination, in: after)
            if link.resolve(in: after, from: id) == destinationKey {
                if link.isWikiNote {
                    unchanged[destination, default: [:]][link.target, default: 0] += 1
                } else if old != destinationKey || (link.isImage && priorID != id) {
                    // Adjacent files can move together, then separate on an Undo collision.
                    return Edit(range: range, text: link.raw, destination: destination, link: link)
                }
                return nil
            }
            guard let replacement = link.replacement(for: destination, in: after, from: id) else {
                skipped += 1
                return nil
            }
            return Edit(range: range, text: replacement, destination: destination, link: link)
        }.sorted { $0.range.location < $1.range.location }
        var end = 0
        let input = source as NSString
        for edit in edits {
            guard edit.range.location >= end, NSMaxRange(edit.range) <= input.length,
                  input.substring(with: edit.range).utf8.elementsEqual(edit.link.raw.utf8) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            end = NSMaxRange(edit.range)
        }
        return edits
    }

    static func apply(_ edits: [Edit], to source: String) -> String {
        let output = NSMutableString(string: source)
        for edit in edits.reversed() { output.replaceCharacters(in: edit.range, with: edit.text) }
        return output as String
    }
}
