import { getMarkRange, InputRule, type Range } from "@tiptap/core";
import Link, { isAllowedUri } from "@tiptap/extension-link";
import { closeHistory } from "@tiptap/pm/history";
import { Mark } from "@tiptap/pm/model";
import { TextSelection, type EditorState, type Transaction } from "@tiptap/pm/state";
import { literalLinkPrefix } from "./wiki-link";

function destination(value: string) {
  const url = value.trim();
  if (!url || /[\s\p{Cc}<>\\|]/u.test(url) || url.startsWith("//")) return null;
  if (/^#[^#]/.test(url)) return url;
  if (!/^[^/?#]*:/.test(url) && /^[^?#]+\.md(?:[?#]|$)/i.test(url)) return url;
  const domain = /^(?:[\w-]+\.)+[a-z]{2,}(?::\d+)?(?:[/?#]|$)/i;
  const href = domain.test(url) ? "https://" + url : url;
  if (!/^(?:https?:\/\/|mailto:|tel:).+/i.test(href) || !isAllowedUri(href)) return null;
  return URL.canParse(href) ? href : null;
}

function textOnly(state: EditorState, { from, to }: Range) {
  const start = state.doc.resolve(from);
  if (!start.sameParent(state.doc.resolve(to)) || !start.parent.isTextblock ||
      !start.parent.type.allowsMarkType(state.schema.marks.link)) return false;
  return state.doc.slice(from, to).content.content.every(node =>
    node.isText && !state.schema.marks.code.isInSet(node.marks));
}

function finish(tr: Transaction, end: number) {
  const cursor = TextSelection.create(tr.doc, end);
  return closeHistory(tr.setSelection(cursor))
    .setStoredMarks(tr.doc.type.schema.marks.link.removeFromSet(cursor.$from.marks()))
    .setMeta("preventAutolink", true)
    .setMeta("labeledLink", true);
}

// Link's markdownLinks option also changes paste. Only extend typing here.
export const LabeledLink = Link.extend({
  addInputRules() {
    return [new InputRule({
      find: /\[([^\[\]\r\n]+)\]\(((?:[^\s()]|\([^\s()]*\))+)\)$/,
      handler: ({ state, range, match }) => {
        const { from, to } = range;
        const { doc, tr, schema } = state;
        const start = doc.resolve(from);
        const href = destination(match[2]);
        if (!href || !match[1].trim() || !textOnly(state, range) ||
            doc.rangeHasMark(from, to, schema.marks.link) ||
            literalLinkPrefix(start.parent.textBetween(0, start.parentOffset, "", "\ufffc"))) return null;
        const end = from + match[1].length;
        tr.delete(end + 1, to).delete(from, from + 1);
        finish(tr.addMark(from, end, schema.marks.link.create({ href })), end);
      },
    })];
  },
  onTransaction({ editor, transaction }) {
    // Keep the first keystroke after a conversion or dialog edit in a new undo group.
    if (transaction.getMeta("labeledLink")) editor.view.dispatch(closeHistory(editor.state.tr));
  },
});

export function linkTarget(state: EditorState, slash?: Range) {
  const { selection, doc, schema } = state;
  if (!(selection instanceof TextSelection)) return null;
  const link = schema.marks.link;
  const existing = !slash && getMarkRange(selection.$from, link);
  const editing = existing && selection.to <= existing.to;
  const range = editing ? existing : slash ?? selection;
  const { from, to } = range;
  if (!textOnly(state, range) || (!editing && doc.rangeHasMark(from, to, link))) return null;
  const nodes = doc.slice(from, to).content.content;
  const marks = nodes[0]?.marks ?? state.storedMarks ?? selection.$from.marks();
  if (schema.marks.code.isInSet(marks)) return null;
  return {
    from, to, text: slash ? "" : doc.textBetween(from, to),
    link: link.isInSet(marks),
    marks: nodes.every(node => Mark.sameSet(node.marks, marks)) ? marks : null,
  };
}

export function changeLink(state: EditorState, target: NonNullable<ReturnType<typeof linkTarget>>,
                           change: { text: string; url: string } | null) {
  const { from, to, marks } = target;
  const { tr, schema } = state;
  if (!change) return target.link ? finish(tr.removeMark(from, to, target.link), to) : null;
  const href = destination(change.url);
  if (!href || !change.text.trim()) return null;
  const end = from + change.text.length;
  if (target.text !== change.text) {
    if (!marks) return null;
    tr.replaceWith(from, to, schema.text(change.text, marks));
  }
  return finish(tr.addMark(from, end, schema.marks.link.create({ ...target.link?.attrs, href })), end);
}
