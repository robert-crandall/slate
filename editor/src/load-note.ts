import type { Editor } from "@tiptap/core";
import { EditorState } from "@tiptap/pm/state";
import type { ParseResult } from "../vendor/lydie-markdown/src/index";

export function loadNoteContent(editor: Editor, parsed: ParseResult) {
  editor.commands.setContent(parsed.doc.toJSON(), { emitUpdate: false });

  // Keep TipTap's normalized document, but start both history stacks empty.
  const { doc, selection, plugins } = editor.state;
  editor.view.updateState(EditorState.create({ doc, selection, plugins }));
}
