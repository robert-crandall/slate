import type { Editor } from "@tiptap/core";
import { EditorState, Plugin, type Transaction } from "@tiptap/pm/state";
import { closeHistory, isHistoryTransaction, undoDepth } from "@tiptap/pm/history";
import type { Node } from "@tiptap/pm/model";
import type { ParseResult } from "../vendor/lydie-markdown/src/index";
import { parseWikiTarget } from "../vendor/lydie-markdown/src/parse";

export function loadNoteContent(editor: Editor, parsed: ParseResult) {
  editor.commands.setContent(parsed.doc.toJSON(), { emitUpdate: false });

  // Keep TipTap's normalized document, but start both history stacks empty.
  const { doc, selection, plugins } = editor.state;
  editor.view.updateState(EditorState.create({ doc, selection, plugins }));
}

// A table hard break, for example, parses back as rawInline("<br>").
// Only compare link-bearing attributes across the saved and live documents.
function linkNodes(doc: Node) {
  const nodes: { node: Node; pos: number; kind: string; target: string; identity: string }[] = [];
  doc.descendants((node, pos) => {
    const type = node.type.name;
    if (type === "callout" && node.attrs.title?.includes("[[")) {
      nodes.push({ node, pos, kind: type, target: node.attrs.title, identity: node.attrs.kind });
      return;
    }
    // Removing the surrounding text turns an inline embed into a block on disk.
    const inline = type === "rawInline" && node.attrs.source.startsWith("![[");
    if (!inline && type !== "wikiLink" && type !== "embed") return;
    const { target, heading, blockId, alias } = inline
      ? parseWikiTarget(node.attrs.source.slice(3, -2)) : node.attrs;
    nodes.push({ node, pos, kind: inline ? "embed" : type, target, identity: JSON.stringify([heading, blockId, alias]) });
  });
  return nodes;
}

type LinkNode = ReturnType<typeof linkNodes>[number];

// Undo of a replacement can restore a whole slice, including the old target.
// Track only atoms we changed, never a global substitution for a reused name.
const previousTargets = new WeakMap<Node, string>();

function setTarget(tr: Transaction, { node, pos, kind, target }: LinkNode, replacement: string) {
  if (node.type.name === "rawInline") {
    tr.setNodeAttribute(pos, "source", "![[" + replacement + node.attrs.source.slice(3 + target.length));
  } else {
    tr.setNodeAttribute(pos, kind === "callout" ? "title" : "target", replacement);
  }
  previousTargets.set(tr.doc.nodeAt(pos)!, target);
}

const linkHistory = new Plugin({
  appendTransaction(transactions, before, after) {
    if (!transactions.some(isHistoryTransaction) || undoDepth(after) >= undoDepth(before)) return;
    const prior = linkNodes(before.doc);
    const restored = linkNodes(after.doc);
    if (prior.length !== restored.length) return;
    const tr = after.tr.setMeta("addToHistory", false);
    restored.forEach((link, i) => {
      const moved = prior[i];
      if (moved.kind === link.kind && moved.identity === link.identity &&
          previousTargets.get(moved.node) === link.target) {
        setTarget(tr, link, moved.target);
      }
    });
    return tr.docChanged ? tr : undefined;
  },
});

export function applyLinkEdits(editor: Editor, original: ParseResult, parsed: ParseResult) {
  const before = linkNodes(original.doc);
  const after = linkNodes(parsed.doc);
  const live = linkNodes(editor.state.doc);
  if (before.length !== after.length || before.length !== live.length) return;
  if (!editor.state.plugins.includes(linkHistory)) editor.registerPlugin(linkHistory);
  const tr = closeHistory(editor.state.tr).setMeta("addToHistory", false);
  live.forEach((link, index) => {
    const { kind, target, identity } = link;
    const old = before[index];
    const next = after[index];
    if (old.target !== target || next.target === target) return;
    if (old.kind !== kind || next.kind !== kind || old.identity !== identity || next.identity !== identity) return;
    setTarget(tr, link, next.target);
  });
  editor.view.dispatch(tr);
}
