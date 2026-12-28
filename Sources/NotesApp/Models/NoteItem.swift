import Foundation
import CoreTransferable
import UniformTypeIdentifiers

struct NoteDragItem: Codable, Hashable, Sendable, Transferable {
    let vaultPath: String
    let noteID: String

    private static let payloadPrefix = Data("slate-note-drag-v1:".utf8)

    func encodedPayload() throws -> Data {
        var data = Self.payloadPrefix
        data.append(try JSONEncoder().encode(self))
        return data
    }

    static func decodePayload(_ data: Data) throws -> NoteDragItem {
        guard data.starts(with: payloadPrefix) else {
            throw CocoaError(.coderReadCorrupt)
        }
        let jsonData = data.dropFirst(payloadPrefix.count)
        return try JSONDecoder().decode(NoteDragItem.self, from: Data(jsonData))
    }

    static var transferRepresentation: some TransferRepresentation {
        // Use `.data` rather than `.json`: on macOS SwiftUI, `.dropDestination(for:)`
        // silently drops `public.json` payloads even after `isTargeted` fires.
        DataRepresentation(contentType: .data) { item in
            try item.encodedPayload()
        } importing: { data in
            try Self.decodePayload(data)
        }
    }
}

enum NoteDropDestination: Hashable, Sendable {
    case folder(String)
    case notesSection
    case archiveSection
}

struct FolderBreadcrumb: Identifiable, Hashable, Sendable {
    let id: String
    let name: String

    static func breadcrumbs(forFolderPath folderPath: String, isArchived: Bool) -> [FolderBreadcrumb] {
        guard !folderPath.isEmpty else { return [] }
        var parts = folderPath.split(separator: "/").map(String.init)
        var acc = ""
        if isArchived, parts.first == "_archive" {
            parts.removeFirst()
            acc = "_archive"
        }
        return parts.map { part in
            acc = acc.isEmpty ? part : "\(acc)/\(part)"
            return FolderBreadcrumb(id: acc, name: part)
        }
    }
}

private extension String {
    func decodingMarkdownReferences() -> String {
        guard contains("&") else { return self }
        // Consume escaped backslashes and ampersands before matching references.
        let reference = #/\\[\\&]|&(amp|lt|gt|quot|apos|nbsp|#[0-9]{1,7}|#[xX][0-9A-Fa-f]{1,6});/#
        return replacing(reference.matchingSemantics(.unicodeScalar)) { match in
            guard let name = match.1 else { return String(match.0) }
            switch name {
            case "amp": return "&"
            case "lt": return "<"
            case "gt": return ">"
            case "quot": return "\""
            case "apos": return "'"
            case "nbsp": return "\u{A0}"
            default:
                let hex = name.hasPrefix("#x") || name.hasPrefix("#X")
                guard let value = UInt32(name.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10),
                      value != 0, let scalar = Unicode.Scalar(value) else { return String(match.0) }
                // Inline whitespace must not change source line numbers.
                return Character(scalar).isNewline ? " " : String(scalar)
            }
        }
    }
}

struct NoteItem: Identifiable, Hashable, Sendable {
    /// Vault-relative POSIX path, e.g. "Projects/Roadmap.md" or "_archive/Old Note.md"
    let id: String
    let relativePath: String
    let title: String
    let folderPath: String
    let isArchived: Bool
    let modifiedAt: Date
    let byteSize: Int64
    let wordCount: Int
    let lineCount: Int
    let content: String
    let displayTitle: String
    let visibleContent: String
    let searchPreview: String
    /// Precomputed 2-line plain-text preview for the 3-pane note list.
    let previewSnippet: String

    init(relativePath: String, title: String, folderPath: String, isArchived: Bool,
         modifiedAt: Date, byteSize: Int64, content: String) {
        self.id = relativePath
        self.relativePath = relativePath
        self.title = title
        self.folderPath = folderPath
        self.isArchived = isArchived
        self.modifiedAt = modifiedAt
        self.byteSize = byteSize
        self.content = content
        wordCount = content.split(whereSeparator: \.isWhitespace).count
        lineCount = content.isEmpty ? 0 : content.components(separatedBy: .newlines).count
        displayTitle = title.decodingMarkdownReferences()
        visibleContent = content.decodingMarkdownReferences()
        searchPreview = Self.firstNonEmptyPreview(of: content)
        previewSnippet = Self.makePreviewSnippet(content: content, title: displayTitle)
    }

    func replacingContent(_ text: String) -> NoteItem {
        NoteItem(relativePath: relativePath, title: title, folderPath: folderPath, isArchived: isArchived,
                 modifiedAt: Date(), byteSize: Int64(text.utf8.count), content: text)
    }

    var pathComponents: [String] {
        relativePath.split(separator: "/").map(String.init)
    }

    var folderBreadcrumbs: [FolderBreadcrumb] {
        FolderBreadcrumb.breadcrumbs(forFolderPath: folderPath, isArchived: isArchived)
    }

    var displayFolder: String {
        if isArchived {
            let stripped = relativePath.hasPrefix("_archive/")
                ? String(relativePath.dropFirst("_archive/".count))
                : relativePath
            let dir = (stripped as NSString).deletingLastPathComponent
            return dir.isEmpty ? "Archive" : "Archive / \(dir)"
        }
        return folderPath.isEmpty ? "Vault Root" : folderPath
    }

    private static func firstNonEmptyPreview(of content: String) -> String {
        var preview = ""
        content.enumerateLines { line, stop in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed == "---" { return }
            let decoded = trimmed.decodingMarkdownReferences()
            if decoded.allSatisfy(\.isWhitespace) { return }
            preview = String(decoded.prefix(140))
            stop = true
        }
        return preview
    }

    /// Build a concise 2-line plain-text preview without scanning full files on render.
    private static func makePreviewSnippet(content: String, title: String) -> String {
        var collected: [String] = []
        var firstLine = true
        var inPotentialFrontmatter = false
        var frontmatterBuffer: [String] = []
        var scannedBodyLines = 0

        func acceptLine(_ rawLine: String) {
            scannedBodyLines += 1
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return }
            if trimmed == "---" || trimmed == "***" { return }
            var cleaned = trimmed
            while cleaned.hasPrefix("#") {
                cleaned.removeFirst()
            }
            cleaned = cleaned.trimmingCharacters(in: .whitespaces)
            if cleaned.hasPrefix("- [ ] ") || cleaned.hasPrefix("- [x] ") || cleaned.hasPrefix("- [X] ") {
                cleaned = String(cleaned.dropFirst(6))
            } else if cleaned.hasPrefix("- ") || cleaned.hasPrefix("* ") || cleaned.hasPrefix("> ") {
                cleaned = String(cleaned.dropFirst(2))
            }
            cleaned = cleaned.decodingMarkdownReferences()
            if cleaned.allSatisfy(\.isWhitespace) { return }
            if collected.isEmpty && cleaned.caseInsensitiveCompare(title) == .orderedSame {
                return
            }
            collected.append(cleaned)
        }

        content.enumerateLines { rawLine, stop in
            if firstLine {
                firstLine = false
                if rawLine.trimmingCharacters(in: .whitespacesAndNewlines) == "---" {
                    inPotentialFrontmatter = true
                    return
                }
            }

            if inPotentialFrontmatter {
                let marker = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if marker == "---" || marker == "..." {
                    inPotentialFrontmatter = false
                    frontmatterBuffer.removeAll(keepingCapacity: false)
                    return
                }
                if frontmatterBuffer.count < 64 {
                    frontmatterBuffer.append(rawLine)
                }
                return
            }

            acceptLine(rawLine)
            if collected.count >= 2 || scannedBodyLines >= 24 {
                stop = true
            }
        }

        // Opening `---` had no closing delimiter; treat it as a horizontal rule and scan buffered lines.
        if inPotentialFrontmatter {
            for rawLine in frontmatterBuffer {
                acceptLine(rawLine)
                if collected.count >= 2 || scannedBodyLines >= 24 {
                    break
                }
            }
        }

        return collected.joined(separator: " ")
    }
}

enum NoteListSortOrder: String, CaseIterable, Identifiable {
    case modifiedNewest = "Modified (Newest)"
    case modifiedOldest = "Modified (Oldest)"
    case titleAscending = "Title (A–Z)"

    var id: String { rawValue }
}

struct NoteHeading: Identifiable, Hashable, Sendable {
    let id: Int
    let level: Int
    let text: String
    let index: Int
}

struct FolderNode: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    var subfolders: [FolderNode]
    var notes: [NoteItem]

    var isArchived: Bool {
        id.hasPrefix("_archive/")
    }

    var totalNoteCount: Int {
        notes.count + subfolders.reduce(0) { $0 + $1.totalNoteCount }
    }
}

struct SearchResult: Identifiable, Hashable, Sendable {
    let id: String
    let note: NoteItem
    let score: Int
    let snippet: String
    let matchedLineNumber: Int?
    let matchKind: MatchKind

    enum MatchKind: String, Sendable {
        case title = "Title"
        case path = "Path"
        case content = "Content"
    }
}

struct GitStatusSummary: Sendable, Equatable {
    let isGitRepo: Bool
    let branch: String
    let modifiedCount: Int
    let untrackedCount: Int
    let aheadCount: Int
    let behindCount: Int
    let lastCommitRelative: String
    let lastCommitMessage: String
    let dirtyPaths: Set<String>

    var totalDirtyCount: Int { modifiedCount + untrackedCount }
    var isClean: Bool { totalDirtyCount == 0 }

    static let empty = GitStatusSummary(
        isGitRepo: false,
        branch: "",
        modifiedCount: 0,
        untrackedCount: 0,
        aheadCount: 0,
        behindCount: 0,
        lastCommitRelative: "",
        lastCommitMessage: "",
        dirtyPaths: []
    )
}

struct GitCommitDiff: Identifiable, Hashable, Sendable {
    let id: String
    let shortHash: String
    let message: String
    let author: String
    let relativeDate: String
    let diffText: String
    let isWorkingTree: Bool
}

struct ToastMessage: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let undoLabel: String?
    let undoAction: (@MainActor () -> Void)?

    static func == (lhs: ToastMessage, rhs: ToastMessage) -> Bool {
        lhs.id == rhs.id && lhs.text == rhs.text && lhs.undoLabel == rhs.undoLabel
    }
}

struct ErrorBanner: Identifiable, Equatable {
    let id = UUID()
    let summary: String
    let details: String
    let retryAction: (@MainActor () -> Void)?
    var failedDraftID: String?

    static func == (lhs: ErrorBanner, rhs: ErrorBanner) -> Bool {
        lhs.id == rhs.id && lhs.summary == rhs.summary && lhs.details == rhs.details
    }
}

enum EditorSurfaceMode: String, CaseIterable, Identifiable {
    case wysiwyg = "Editor"
    case source = "Markdown"

    var id: String { rawValue }
}

enum InspectorTab: String, CaseIterable, Identifiable {
    case info = "Outline"
    case history = "History"

    var id: String { rawValue }
}

enum SidebarSection: String, CaseIterable, Identifiable {
    case notes = "Notes"
    case recent = "Recent"
    case archive = "Archive"

    var id: String { rawValue }
}
