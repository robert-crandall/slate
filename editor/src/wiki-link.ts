import { InputRule, type Range } from "@tiptap/core";
import { closeHistory } from "@tiptap/pm/history";
import type { Node, ResolvedPos } from "@tiptap/pm/model";
import type { EditorState, Transaction } from "@tiptap/pm/state";
import { parseWikiTarget } from "../vendor/lydie-markdown/src/parse";

export interface WikiSuggestion {
  title: string;
  path: string;
  target: string;
}

function isEscaped(text: string, offset: number) {
  let start = offset;
  while (start > 0 && text[start - 1] === "\\") start--;
  return (offset - start) % 2 !== 0;
}

export function literalLinkPrefix(prefix: string) {
  if (/[!\[]$/.test(prefix) || isEscaped(prefix, prefix.length)) return true;
  // Inline code only acquires a code mark when the closing backtick is typed.
  let openTicks = 0;
  for (const run of prefix.matchAll(/`+/g)) {
    const length = run[0].length;
    if (!openTicks) openTicks = isEscaped(prefix, run.index) ? length - 1 : length;
    else if (length === openTicks) openTicks = 0;
  }
  return openTicks > 0;
}

// Tables flatten nested blocks to text and escape only the wiki alias separator.
export function canStoreLink(start: ResolvedPos, alias?: string | null) {
  const { tableCell, tableHeader } = start.doc.type.schema.nodes;
  for (let depth = start.depth - 1; depth > 0; depth--) {
    const type = start.node(depth).type;
    if ((type === tableCell || type === tableHeader) &&
        (depth !== start.depth - 1 || alias?.includes("|"))) return false;
  }
  return true;
}

function wikiText(doc: Node, range: Range, alias?: string | null) {
  const start = doc.resolve(range.from);
  const text = start.nodeAfter;
  // Never swallow an atom, a mark boundary, an escape, or an embed prefix.
  if (!text?.isText || text.nodeSize < range.to - range.from ||
      start.parent.type.spec.code || literalLinkPrefix(start.nodeBefore?.text ?? "") ||
      text.marks.some(mark => mark.type.spec.code || mark.type.name === "link")) return null;
  return canStoreLink(start, alias) ? text : null;
}

export function preventWikiAutolink(tr: Transaction) {
  if (!tr.docChanged || !tr.selection.empty) return;
  const { $from } = tr.selection;
  const match = /\[\[(?:\\[^\[\r\n]|[^\[\]\\\r\n])*\s$/.exec($from.nodeBefore?.text ?? "");
  if (match && wikiText(tr.doc, { from: $from.pos - match[0].length, to: $from.pos })) {
    tr.setMeta("preventAutolink", true);
  }
}

function replaceWikiText(state: EditorState, range: Range, value: string) {
  const attrs = parseWikiTarget(value);
  const text = wikiText(state.doc, range, attrs.alias);
  if (!text || (!attrs.target.trim() && !attrs.heading?.trim())) return null;
  const link = state.schema.nodes.wikiLink.create(attrs, null, text.marks);
  return closeHistory(state.tr.replaceWith(range.from, range.to, link));
}

export const wikiLinkInputRule = new InputRule({
  find: /\[\[((?:\\[^\[\r\n]|[^\[\]\\\r\n])+)\]\]$/,
  handler: ({ state, range, match }) => {
    if (!replaceWikiText(state, range, match[1])) return null;
  },
});

export function wikiTrigger(state: EditorState) {
  const { $from, empty } = state.selection;
  if (!empty || $from.parent.type.spec.code || state.storedMarks?.some(mark => mark.type.spec.code)) return null;
  const match = /\[\[([^\[\]\r\n#|\\]*)$/.exec($from.nodeBefore?.text ?? "");
  if (!match) return null;
  const range = { from: $from.pos - match[0].length, to: $from.pos };
  return wikiText(state.doc, range) ? { range, query: match[1] } : null;
}

export function completeWikiLink(state: EditorState, target: string) {
  const trigger = wikiTrigger(state);
  if (!trigger) return null;
  const { from, to } = trigger.range;
  const closed = state.selection.$from.nodeAfter?.text?.startsWith("]]");
  return replaceWikiText(state, { from, to: closed ? to + 2 : to }, target);
}
