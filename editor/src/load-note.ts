import type { Editor } from "@tiptap/core";
import { EditorState, Plugin, type Transaction } from "@tiptap/pm/state";
import { closeHistory, isHistoryTransaction } from "@tiptap/pm/history";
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
    if (type === "rawBlock" && node.attrs.source.includes("[[")) {
      nodes.push({ node, pos, kind: type, target: node.attrs.source, identity: type });
      return;
    }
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
const previousTargets = new WeakMap<Node, Set<string>>();

function setTarget(tr: Transaction, { node, pos, kind, target }: LinkNode, replacement: string, prior = node) {
  if (node.type.name === "rawInline") {
    tr.setNodeAttribute(pos, "source", "![[" + replacement + node.attrs.source.slice(3 + target.length));
  } else {
    const attr = kind === "rawBlock" ? "source" : kind === "callout" ? "title" : "target";
    tr.setNodeAttribute(pos, attr, replacement);
  }
  const names = new Set(previousTargets.get(prior));
  names.add(target);
  names.delete(replacement);
  previousTargets.set(tr.doc.nodeAt(pos)!, names);
}

const linkHistory = new Plugin({
  appendTransaction(transactions, before, after) {
    if (!transactions.some(isHistoryTransaction)) return;
    const prior = linkNodes(before.doc);
    const unchanged = new Set(prior.map(link => link.node));
    const restored = linkNodes(after.doc);
    const retained = new Set(restored.map(link => link.node));
    const moved = prior.filter(link => !retained.has(link.node) && previousTargets.has(link.node));
    const tr = after.tr.setMeta("addToHistory", false);
    for (const link of restored) {
      if (unchanged.has(link.node)) continue;
      const matches = moved.filter(old => old.kind === link.kind && previousTargets.get(old.node)?.has(link.target));
      const first = matches[0];
      if (first && matches.every(old => old.target === first.target)) setTarget(tr, link, first.target, first.node);
    }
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
