import type { Editor } from "@tiptap/core";
import { EditorState } from "@tiptap/pm/state";
import { closeHistory } from "@tiptap/pm/history";
import type { Node } from "@tiptap/pm/model";
import type { ParseResult } from "../vendor/lydie-markdown/src/index";

export function loadNoteContent(editor: Editor, parsed: ParseResult) {
  editor.commands.setContent(parsed.doc.toJSON(), { emitUpdate: false });

  // Keep TipTap's normalized document, but start both history stacks empty.
  const { doc, selection, plugins } = editor.state;
  editor.view.updateState(EditorState.create({ doc, selection, plugins }));
}

// A target splice changes atom attributes, not document positions. TipTap may
// have normalized other content (e.g. added a trailing paragraph) on load.
export function applyLinkEdits(editor: Editor, parsed: ParseResult) {
  const attrs = (node: Node) => {
    switch (node.type.name) {
      case "wikiLink": case "embed": return "target";
      case "rawInline": case "rawBlock": return "source";
    }
  };
  const atoms: Node[] = [];
  parsed.doc.descendants(node => { if (attrs(node)) atoms.push(node); });
  const tr = closeHistory(editor.state.tr).setMeta("addToHistory", false);
  let index = 0;
  tr.doc.descendants((node, pos) => {
    const attr = attrs(node);
    if (!attr) return;
    const next = atoms[index++];
    if (next?.type.name === node.type.name && next.attrs[attr] !== node.attrs[attr]) {
      tr.setNodeAttribute(pos, attr, next.attrs[attr]);
    }
  });
  editor.view.dispatch(tr);
}
