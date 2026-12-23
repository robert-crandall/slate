import SwiftUI
import AppKit

/// Clean native NSTextView Markdown editor with smooth macOS editing, undo/redo,
/// crisp sans-serif body typography, and read-only guard.
struct MarkdownEditorView: NSViewRepresentable {
    let controller: EditorBridgeController
    @Binding var text: String
    let palette: Palette
    let isEditable: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = true
        scrollView.backgroundColor = palette.nsCanvas
        scrollView.borderType = .noBorder

        let textView = NSTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isContinuousSpellCheckingEnabled = true
        textView.usesFindBar = true
        textView.isEditable = isEditable
        textView.isSelectable = true
        textView.drawsBackground = true
        textView.backgroundColor = palette.nsCanvas
        textView.textColor = palette.nsInkPrimary
        textView.insertionPointColor = palette.nsAccent
        textView.font = NSFont.systemFont(ofSize: 15, weight: .regular)
        textView.textContainerInset = NSSize(width: 36, height: 28)

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = 5
        textView.defaultParagraphStyle = paragraphStyle
        textView.typingAttributes = [
            .font: NSFont.systemFont(ofSize: 15, weight: .regular),
            .foregroundColor: palette.nsInkPrimary,
            .paragraphStyle: paragraphStyle
        ]

        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

        textView.string = text
        controller.sourceView = textView
        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? NSTextView else { return }

        scrollView.backgroundColor = palette.nsCanvas
        textView.backgroundColor = palette.nsCanvas
        textView.textColor = palette.nsInkPrimary
        textView.insertionPointColor = palette.nsAccent
        textView.isEditable = isEditable

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = 5
        textView.typingAttributes = [
            .font: NSFont.systemFont(ofSize: 15, weight: .regular),
            .foregroundColor: palette.nsInkPrimary,
            .paragraphStyle: paragraphStyle
        ]

        if !textView.string.utf8.elementsEqual(text.utf8) {
            let selected = textView.selectedRange()
            textView.string = text
            let clamped = NSRange(location: min(selected.location, text.utf16.count), length: 0)
            textView.setSelectedRange(clamped)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MarkdownEditorView
        private let history = SourceHistory()

        init(_ parent: MarkdownEditorView) {
            self.parent = parent
        }

        func undoManager(for view: NSTextView) -> UndoManager? { history }

        func textDidChange(_ notification: Notification) {
            guard !history.replaying, let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
        }
    }
}

// NSTextView records absolute UTF-16 offsets. Run older native actions in
// their original coordinates, then reapply the still-matching link splices.
@MainActor
private final class SourceHistory: UndoManager {
    weak var view: NSTextView?
    private var depth = 0
    private var patches: [(depth: Int, before: WikiLinkEdits.Receipt, after: WikiLinkEdits.Receipt)] = []
    private(set) var replaying = false

    override func beginUndoGrouping() {
        if groupingLevel == 0 && !isUndoing && !isRedoing {
            for i in patches.indices { patches[i].depth = min(depth, patches[i].depth) }
            depth += 1
        }
        super.beginUndoGrouping()
    }

    func record(_ edits: [WikiLinkEdits.Edit], in view: NSTextView) {
        guard canUndo || canRedo else { return }
        self.view = view
        let before = WikiLinkEdits.Receipt(written: view.string, inverse: edits)
        let after = WikiLinkEdits.apply(edits, to: view.string)
        if let last = patches.last, last.depth == depth, last.after.written.utf8.elementsEqual(view.string.utf8),
           last.before.written.utf8.elementsEqual(after.written.utf8) {
            patches.removeLast()
            return
        }
        patches.append((depth, before, after))
    }

    override func undo() {
        guard canUndo else { return }
        replay(at: depth) {
            super.undo()
            depth -= 1
        }
    }

    override func redo() {
        guard canRedo else { return }
        replay(at: depth + 1) {
            super.redo()
            depth += 1
        }
    }

    private func replay(at level: Int, _ action: () -> Void) {
        let active = patches.filter { $0.depth >= level }
        guard let view, !active.isEmpty else { return action() }
        var original = view.string
        var reverse: [[WikiLinkEdits.Edit]] = []
        // Never run an offset-based action on a partially reverted document.
        do {
            for patch in active.reversed() {
                let edits = try WikiLinkEdits.match(patch.after, in: original)
                guard edits.count == patch.after.inverse.count else { NSSound.beep(); return }
                reverse.append(edits)
                original = WikiLinkEdits.apply(edits, to: original).written
            }
            replaying = true
            for edits in reverse { view.spliceTargets(edits) }
            action()
            for patch in active {
                view.spliceTargets(try WikiLinkEdits.match(patch.before, in: view.string))
            }
        } catch {
            NSApp.presentError(error)
        }
        replaying = false
        view.didChangeText()
    }
}

extension NSTextView {
    func applyLinkEdits(_ edits: [WikiLinkEdits.Edit]) {
        breakUndoCoalescing()
        (undoManager as? SourceHistory)?.record(edits, in: self)
        spliceTargets(edits)
        didChangeText()
    }

    fileprivate func spliceTargets(_ edits: [WikiLinkEdits.Edit]) {
        func mapped(_ position: Int) -> Int {
            var delta = 0
            for edit in edits {
                if position <= edit.range.location { break }
                if position < NSMaxRange(edit.range) {
                    return edit.range.location + delta + min(position - edit.range.location, edit.text.utf16.count)
                }
                delta += edit.text.utf16.count - edit.range.length
            }
            return position + delta
        }
        let selection = selectedRanges.map { value in
            let range = value.rangeValue
            let start = mapped(range.location)
            return NSValue(range: NSRange(location: start, length: mapped(NSMaxRange(range)) - start))
        }
        for edit in edits.reversed() { textStorage?.replaceCharacters(in: edit.range, with: edit.text) }
        selectedRanges = selection
    }
}
