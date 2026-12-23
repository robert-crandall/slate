import type { Editor } from "@tiptap/core";
import { EditorState } from "@tiptap/pm/state";
import type { ParseResult } from "../vendor/lydie-markdown/src/index";

export function loadNoteContent(editor: Editor, parsed: ParseResult, keepSelection = false) {
  const previous = keepSelection ? editor.state.selection : null;
  editor.commands.setContent(parsed.doc.toJSON(), { emitUpdate: false });

  // Keep TipTap's normalized document, but start both history stacks empty.
  const { doc, selection, plugins } = editor.state;
  const cursor = previous && previous.to <= doc.content.size ? previous.getBookmark().resolve(doc) : selection;
  editor.view.updateState(EditorState.create({ doc, selection: cursor, plugins }));
}
