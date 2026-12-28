import type { Editor } from "@tiptap/core";
import { EditorState } from "@tiptap/pm/state";
import type { ParseResult } from "../vendor/lydie-markdown/src/index";

export function loadNoteContent(editor: Editor, parsed: ParseResult, keepSelection = false) {
  const previous = keepSelection ? editor.state.selection : null;
  // A selection carried over from the previous note can look like a URL paste.
  const incoming = parsed.doc;
  const unlinked = incoming.rangeHasMark(0, incoming.content.size, incoming.type.schema.marks.unlinked);
  editor.chain().setMeta("preventAutolink", unlinked).setContent(incoming.toJSON(), { emitUpdate: false }).run();

  // Keep TipTap's normalized document, but start both history stacks empty.
  const { doc, selection, plugins } = editor.state;
  const cursor = previous && previous.to <= doc.content.size ? previous.getBookmark().resolve(doc) : selection;
  editor.view.updateState(EditorState.create({ doc, selection: cursor, plugins }));
}
