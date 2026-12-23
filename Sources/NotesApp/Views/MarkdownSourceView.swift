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
        private let history = UndoManager()

        init(_ parent: MarkdownEditorView) {
            self.parent = parent
        }

        func undoManager(for view: NSTextView) -> UndoManager? { history }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
        }
    }
}

extension NSTextView {
    func reloadMarkdown(_ markdown: String, edits: [WikiLinkEdits.Edit]) {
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
        breakUndoCoalescing()
        string = markdown
        undoManager?.removeAllActions()
        selectedRanges = selection
    }
}
