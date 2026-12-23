import { InputRule, type Range } from "@tiptap/core";
import { closeHistory } from "@tiptap/pm/history";
import type { EditorState } from "@tiptap/pm/state";
import { parseWikiTarget } from "../vendor/lydie-markdown/src/parse";

export interface WikiSuggestion {
  title: string;
  path: string;
  target: string;
}

function wikiText(state: EditorState, range: Range) {
  const start = state.doc.resolve(range.from);
  const text = start.nodeAfter;
  const prefix = start.nodeBefore?.text ?? "";
  // Never swallow an atom, a mark boundary, an escape, or an embed prefix.
  if (!text?.isText || text.nodeSize < range.to - range.from ||
      start.parent.type.spec.code || /[!\\\[]$/.test(prefix) ||
      text.marks.some(mark => mark.type.spec.code || mark.type.name === "link")) return null;
  // Inline code only acquires a code mark when the closing backtick is typed.
  if ((prefix.match(/`+/g)?.length ?? 0) % 2 !== 0) return null;
  return text;
}

function replaceWikiText(state: EditorState, range: Range, value: string) {
  const text = wikiText(state, range);
  const attrs = parseWikiTarget(value);
  if (!text || !attrs.target.trim() || value.endsWith("\\")) return null;
  const link = state.schema.nodes.wikiLink.create(attrs, null, text.marks);
  return closeHistory(state.tr.replaceWith(range.from, range.to, link));
}

export const wikiLinkInputRule = new InputRule({
  find: /\[\[([^\[\]\r\n]+)\]\]$/,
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
  return wikiText(state, range) ? { range, query: match[1] } : null;
}

export function completeWikiLink(state: EditorState, target: string) {
  const trigger = wikiTrigger(state);
  return trigger && replaceWikiText(state, trigger.range, target);
}
