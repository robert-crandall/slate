import { getMarkRange, getMarksBetween, InputRule, Mark as TiptapMark, type Range } from "@tiptap/core";
import Link, { isAllowedUri } from "@tiptap/extension-link";
import { closeHistory, isHistoryTransaction } from "@tiptap/pm/history";
import { Mark } from "@tiptap/pm/model";
import { AllSelection, Plugin, TextSelection, type EditorState, type Transaction } from "@tiptap/pm/state";
import { AddMarkStep } from "@tiptap/pm/transform";
import { canStoreLink, literalLinkPrefix } from "./wiki-link";

const domain = /^(?:[\w-]+\.)+[a-z]{2,}(?::\d+)?(?:[/?#]|$)/i;
const autolinkSeparators = /(?<=https?):(?=\/\/)|(?<=www)\.|(?<=\S)@(?=[^\s@.]+\.)/gi;

export function linkDestination(value: string, original?: string) {
  const url = value.trim();
  if (!url || /[\p{Cc}<>\\|]/u.test(url) || url.startsWith("//")) return null;
  // A saved relative path may contain spaces or look exactly like a domain.
  if (value === original && !/^[^/?#]*:/.test(url)) return isAllowedUri(value) ? value : null;
  if (/^#[^#]/.test(url)) return url.replaceAll(" ", "%20");
  // A note name like Guide.md looks like a domain, but belongs to the vault.
  if (/^[^:/?#]+\.md(?:[?#]|$)/i.test(url)) return url.replaceAll(" ", "%20");
  const href = domain.test(url) ? "https://" + url : url;
  if (!/^[^/?#]*:/.test(href) && /^[^?#]+\.md(?:[?#]|$)/i.test(href)) return href.replaceAll(" ", "%20");
  if (value !== original && /\s/.test(url)) return null;
  if (!/^(?:https?:\/\/|mailto:|tel:).+/i.test(href) || !isAllowedUri(href)) return null;
  return URL.canParse(href) ? href : null;
}

function textNodes(state: EditorState, { from, to }: Range, editing = false) {
  const start = state.doc.resolve(from);
  if (!start.sameParent(state.doc.resolve(to)) || !start.parent.isTextblock ||
      !start.parent.type.allowsMarkType(state.schema.marks.link) || !canStoreLink(start)) return null;
  const nodes = state.doc.slice(from, to).content.content;
  // A single-line input cannot represent soft breaks or inline atoms.
  return nodes.every(node => node.isText && !node.text!.includes("\n") &&
    (editing || !state.schema.marks.code.isInSet(node.marks))) ? nodes : null;
}

function finish(tr: Transaction, end: number) {
  const cursor = TextSelection.create(tr.doc, end);
  return closeHistory(tr.setSelection(cursor))
    .setStoredMarks(tr.doc.type.schema.marks.link.removeFromSet(cursor.$from.marks()))
    .setMeta("preventAutolink", true)
    .setMeta("labeledLink", true);
}

export const Unlinked = TiptapMark.create({
  name: "unlinked",
  inclusive: false,
  keepOnSplit: false,
  clearable: false,
  renderHTML: () => ["span", 0],
  addProseMirrorPlugins() {
    const { unlinked, link } = this.editor.schema.marks;
    return [new Plugin({
      filterTransaction(tr) {
        // TipTap appends link marks when whitespace completes a word. Don't
        // reject the keystroke itself, explicit link edits, or history.
        if (!tr.selection.empty || tr.getMeta("preventAutolink") || isHistoryTransaction(tr)) return true;
        return !tr.steps.every((step): step is AddMarkStep => step instanceof AddMarkStep && step.mark.type === link) ||
          !tr.steps.some(step => tr.before.rangeHasMark(step.from, step.to, unlinked));
      },
    })];
  },
});

// Link's markdownLinks option also changes paste. Only extend typing here.
export const LabeledLink = Link.extend({
  excludes: "link unlinked",
  addAttributes() {
    return { ...this.parent?.(), angle: { default: false, rendered: false, parseHTML: () => false } };
  },
  dispatchTransaction({ transaction, next }) {
    if (isHistoryTransaction(transaction)) transaction.setMeta("preventAutolink", true);
    next(transaction);
  },
  addInputRules() {
    return [new InputRule({
      find: /\[([^\[\]\r\n]+)\]\(((?:[^\s()]|\([^\s()]*\))+)\)$/,
      handler: ({ state, range, match }) => {
        const { from, to } = range;
        const { doc, tr, schema } = state;
        const start = doc.resolve(from);
        const href = linkDestination(match[2]);
        if (!href || !match[1].trim() || !textNodes(state, range)) return null;
        const prefix = start.parent.content.cut(0, start.parentOffset).content
          .map(node => node.isText && !schema.marks.code.isInSet(node.marks) ? node.text : "\ufffc").join("");
        if (literalLinkPrefix(prefix)) return null;
        const end = from + match[1].length;
        // A pasted URL's inclusive mark can also cover the closing parenthesis.
        const urlStart = end + 3; // after "]("
        for (const span of getMarksBetween(from, to, doc)) {
          if (span.mark.type !== schema.marks.link) continue;
          const inLabel = span.from > from && span.to <= end + 1;
          const pasted = span.from === urlStart && (span.to === to || span.to === to - 1);
          if (!inLabel && !pasted) return null;
          const text = pasted ? match[2] : doc.textBetween(span.from, span.to);
          const autoHref = domain.test(text) ? this.options.defaultProtocol + "://" + text : text;
          const { href: linked, title } = span.mark.attrs;
          if (title != null) return null;
          if (pasted && linked === href) continue;
          if (inLabel && linked === "mailto:" + text) continue;
          if (!/^https?:\/\//i.test(linked) || linked !== autoHref) return null;
        }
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

interface LinkTarget extends Range {
  text: string;
  link?: Mark;
  marks: readonly Mark[] | null;
}

export function linkTarget(state: EditorState, slash?: Range): LinkTarget | null {
  const { doc, schema } = state;
  const selection = state.selection instanceof AllSelection && doc.childCount === 1 && doc.firstChild?.isTextblock
    ? TextSelection.create(doc, 1, doc.content.size - 1) : state.selection;
  if (!(selection instanceof TextSelection)) return null;
  const link = schema.marks.link;
  const existing = !slash && getMarkRange(selection.$from, link);
  const editing = !!existing && selection.to <= existing.to;
  const range = editing ? existing : slash ?? selection;
  const { from, to } = range;
  const nodes = textNodes(state, range, editing);
  if (!nodes || (!editing && doc.rangeHasMark(from, to, link))) return null;
  const text = doc.textBetween(from, to);
  if (slash && (to !== selection.from || !/^\/[a-z0-9-]*$/i.test(text))) return null;
  const visibleMarks = (marks: readonly Mark[]) => schema.marks.unlinked.removeFromSet(marks);
  const marks = visibleMarks(nodes[0]?.marks ?? state.storedMarks ?? selection.$from.marks());
  const code = schema.marks.code.isInSet(marks);
  if (code && !editing) return null;
  return {
    from, to, text: slash ? "" : text,
    link: link.isInSet(marks),
    marks: !code && nodes.every(node => Mark.sameSet(visibleMarks(node.marks), marks)) ? marks : null,
  };
}

export function changeLink(state: EditorState, target: LinkTarget, change: { text: string; url: string } | null) {
  const { from, to, marks } = target;
  const { tr, schema } = state;
  if (!change) {
    if (!target.link) return null;
    tr.removeMark(from, to, target.link);
    for (const match of target.text.matchAll(autolinkSeparators)) {
      const pos = from + match.index;
      if (!tr.doc.rangeHasMark(pos, pos + 1, schema.marks.code)) {
        tr.addMark(pos, pos + 1, schema.marks.unlinked.create());
      }
    }
    return finish(tr, to);
  }
  const href = linkDestination(change.url, target.link?.attrs.href);
  if (!href || !change.text.trim()) return null;
  const end = from + change.text.length;
  if (target.text !== change.text) {
    if (!marks) return null;
    tr.replaceWith(from, to, schema.text(change.text, marks));
  }
  const angle = target.link?.attrs.href === href && target.link?.attrs.angle;
  return finish(tr.addMark(from, end, schema.marks.link.create({ ...target.link?.attrs, href, angle })), end);
}
