import { Extension } from "@tiptap/core";
import type { Editor } from "@tiptap/core";
import { closeHistory } from "@tiptap/pm/history";
import { Transform } from "@tiptap/pm/transform";
import { Plugin, PluginKey } from "@tiptap/pm/state";
import { Decoration, DecorationSet } from "@tiptap/pm/view";
import { Fragment, type Node as PMNode } from "@tiptap/pm/model";
import { importDoc, normalizeForMarkdown, save, type ParseResult } from "../vendor/lydie-markdown/src/index";

interface MatchRange {
  from: number;
  to: number;
}

interface FindPluginState {
  query: string;
  activeIndex: number;
  matches: MatchRange[];
  decorations: DecorationSet;
}

export const findPluginKey = new PluginKey<FindPluginState>("notesFind");

// Lowercasing can expand a character (İ -> i + combining dot). Both units
// refer to the same original character, not the text that follows it.
function originalOffsets(text: string) {
  const offsets: MatchRange[] = [];
  let from = 0;
  for (const char of text) {
    const to = from + char.length;
    const length = char.toLowerCase().length;
    for (let i = 0; i < length; i++) offsets.push({ from, to });
    from = to;
  }
  return offsets;
}

function computeMatches(doc: PMNode, query: string, advanceFrom = 0): MatchRange[] {
  const needle = query.trim().toLowerCase();
  if (!needle || /^[\uDC00-\uDFFF]|[\uD800-\uDBFF]$/.test(needle)) return [];
  const matches: MatchRange[] = [];
  let text = "";
  let start = 0;
  function flush() {
    const haystack = text.toLowerCase();
    const offsets = haystack.length === text.length ? null : originalOffsets(text);
    let i = haystack.indexOf(needle);
    while (i !== -1) {
      const end = i + needle.length;
      const from = start + (offsets ? offsets[i].from : i);
      const to = start + (offsets ? offsets[end - 1].to : end);
      // Prefer the next untouched match over one overlapping the inserted suffix.
      if (from < advanceFrom && to > advanceFrom) {
        const resume = offsets ? offsets.findIndex(o => o.from >= advanceFrom - start) : advanceFrom - start;
        const next = haystack.indexOf(needle, resume);
        if (next >= 0 && next < end) {
          i = next;
          continue;
        }
      }
      matches.push({ from, to });
      // Never reuse part of an expanded character in the next match.
      i = end;
      while (offsets && offsets[i]?.from === offsets[end - 1].from) i++;
      i = haystack.indexOf(needle, i);
    }
  }
  doc.descendants((node, pos) => {
    if (!node.text) return !node.isAtom;
    // Marks take no space in the document. Atoms and block boundaries do.
    if (pos !== start + text.length) {
      flush();
      start = pos;
      text = "";
    }
    text += node.text;
  });
  flush();
  return matches;
}

function preservesInlineContent(block: PMNode, previous: PMNode, replacement: string) {
  const normalized = normalizeForMarkdown(block);
  if (normalized.eq(block)) return true;
  // Deleting a word may expose an ordinary separator space at the end of a line.
  // Never discard whitespace from the replacement itself or a marked span.
  if (replacement.trim() !== replacement) {
    const lost = (node: PMNode) => node.textContent.length - normalizeForMarkdown(node).textContent.length;
    if (lost(block) > lost(previous)) return false;
  }
  const protectedContent = (node: PMNode) =>
    Fragment.fromArray(node.children.filter(child => !child.isText || child.marks.length > 0));
  return protectedContent(normalized).eq(protectedContent(block));
}

function canSave(original: ParseResult, doc: PMNode) {
  const result = save({ original, doc });
  if (result.verified) return true;
  // Markdown recognizes bare URLs on reload. Allow added link marks only,
  // never changes to the text, existing links or any other formatting.
  const expected = normalizeForMarkdown(importDoc(doc));
  const parsed = normalizeForMarkdown(result.parse.doc);
  const link = parsed.type.schema.marks.link;
  const check = new Transform(parsed);
  parsed.descendants((node, pos) => {
    if (node.isText && link.isInSet(node.marks) && pos < expected.content.size &&
        !link.isInSet(expected.nodeAt(pos)?.marks ?? [])) {
      check.removeMark(pos, pos + node.nodeSize, link);
    }
  });
  return check.doc.eq(expected);
}

export function replaceMatches(editor: Editor, replacement: string, all: boolean, original: ParseResult): number | null {
  const state = findPluginKey.getState(editor.state);
  if (!editor.isEditable || !state?.matches.length) return 0;
  const matches = all ? state.matches : [state.matches[state.activeIndex]];
  const { tr, doc, schema } = editor.state;
  const changedBlocks = new Set<number>();
  for (let i = matches.length - 1; i >= 0; i--) {
    const { from, to } = matches[i];
    const $from = doc.resolve(from);
    changedBlocks.add($from.before($from.parent.isTextblock ? $from.depth : $from.depth - 1));
    if (replacement) tr.replaceWith(from, to, schema.text(replacement, doc.nodeAt(from)!.marks));
    else tr.delete(from, to);
  }
  const advanceFrom = all ? 0 : matches[0].from + replacement.length;
  if (tr.doc.eq(doc)) {
    editor.view.dispatch(editor.state.tr.setMeta(findPluginKey, { advanceFrom }));
  } else {
    // Save verifies normalized content. Check the edited blocks first, before
    // normalization can strip boundary spaces, marks or exposed hard breaks.
    for (const pos of changedBlocks) {
      const block = importDoc(tr.doc.nodeAt(tr.mapping.map(pos))!);
      if (!preservesInlineContent(block, importDoc(doc.nodeAt(pos)!), replacement)) return null;
    }
    if (!canSave(original, tr.doc)) return null;
    tr.setMeta(findPluginKey, { advanceFrom });
    editor.view.dispatch(closeHistory(tr).setMeta("preventAutolink", true));
    editor.view.dispatch(closeHistory(editor.state.tr));
  }
  return matches.length;
}

function buildDecorations(doc: PMNode, matches: MatchRange[], activeIndex: number): DecorationSet {
  if (matches.length === 0) return DecorationSet.empty;
  const decos = matches.map((m, idx) =>
    Decoration.inline(m.from, m.to, {
      class: idx === activeIndex ? "find-match find-match-active" : "find-match",
    }),
  );
  return DecorationSet.create(doc, decos);
}

export const FindHighlightExtension = Extension.create({
  name: "findHighlight",

  addProseMirrorPlugins() {
    return [
      new Plugin<FindPluginState>({
        key: findPluginKey,
        state: {
          init: () => ({
            query: "",
            activeIndex: 0,
            matches: [],
            decorations: DecorationSet.empty,
          }),
          apply(tr, prev) {
            const meta = tr.getMeta(findPluginKey) as
              | { query?: string; activeIndex?: number; advanceFrom?: number }
              | undefined;
            if (!meta && !tr.docChanged) return prev;

            const query = meta?.query ?? prev.query;
            const advanceFrom = meta?.advanceFrom;
            const matches = tr.docChanged || query !== prev.query || advanceFrom !== undefined
              ? computeMatches(tr.doc, query, tr.docChanged ? advanceFrom : 0) : prev.matches;
            const index = advanceFrom === undefined
              ? meta?.activeIndex ?? prev.activeIndex
              : matches.findIndex(match => match.from >= advanceFrom);
            const activeIndex = index >= 0 && index < matches.length ? index : 0;
            return {
              query,
              activeIndex,
              matches,
              decorations: buildDecorations(tr.doc, matches, activeIndex),
            };
          },
        },
        props: {
          decorations(state) {
            return findPluginKey.getState(state)?.decorations ?? DecorationSet.empty;
          },
        },
      }),
    ];
  },
});

export class FindBarController {
  private rootEl = document.querySelector<HTMLElement>(".find-bar")!;
  private inputEl = this.rootEl.querySelector<HTMLInputElement>(".find-input")!;
  private countEl = this.rootEl.querySelector(".find-count")!;
  private row = this.rootEl.querySelector<HTMLElement>("#replace-row")!;
  private replacement = this.row.querySelector("input")!;
  private status = this.rootEl.querySelector('[role="status"]')!;
  private toggle = this.rootEl.querySelector<HTMLButtonElement>('[name="toggle"]')!;
  private replaceBtn = this.row.querySelector<HTMLButtonElement>('[name="replace"]')!;
  private allBtn = this.row.querySelector<HTMLButtonElement>('[name="replace-all"]')!;

  constructor(private editor: Editor, private currentNote: () => ParseResult | null) {
    this.rootEl.querySelector('[name="previous"]')!.addEventListener("click", () => this.step(-1));
    this.rootEl.querySelector('[name="next"]')!.addEventListener("click", () => this.step(1));
    this.rootEl.querySelector('[name="close"]')!.addEventListener("click", () => this.close());
    this.toggle.onclick = () => {
      this.expand(this.row.hidden);
      (this.row.hidden || !this.inputEl.value ? this.inputEl : this.replacement).focus();
    };
    this.replaceBtn.onclick = () => this.replace(false);
    this.allBtn.onclick = () => this.replace(true);
    this.inputEl.oninput = () => this.setQuery(this.inputEl.value, 0, true);
    this.replacement.oninput = () => { this.status.textContent = ""; };
    this.rootEl.addEventListener("keydown", (e) => {
      if (e.isComposing || e.keyCode === 229) return;
      if (e.key === "Escape") {
        e.preventDefault();
        this.close();
      } else if (e.key === "Enter" && e.target instanceof HTMLInputElement) {
        e.preventDefault();
        if (e.target === this.replacement) this.replace(false);
        else this.step(e.shiftKey ? -1 : 1);
      }
    });

    window.addEventListener("keydown", (e) => {
      if (e.key === "Escape" && !e.isComposing && editor.view.dom.contains(e.target as Node)) this.close();
      if ((e.metaKey || e.ctrlKey) && !e.shiftKey && (e.key.toLowerCase() === "f" || (e.altKey && e.code === "KeyF"))) {
        e.preventDefault();
        this.open(e.altKey);
      }
    });
    editor.on("update", () => this.refresh());
  }

  private expand(show: boolean) {
    this.row.hidden = !show;
    this.toggle.setAttribute("aria-expanded", String(show));
    this.status.textContent = "";
  }

  open(withReplace = false) {
    const opening = this.rootEl.hidden;
    this.rootEl.hidden = false;
    this.expand(withReplace && this.editor.isEditable);
    const { from, to } = this.editor.state.selection;
    if (opening || this.editor.view.hasFocus()) {
      const selected = to > from && to - from < 80
        ? this.editor.state.doc.textBetween(from, to, "\n", "\n").trim() : "";
      const useSelection = selected && !selected.includes("\n");
      if (useSelection) this.inputEl.value = selected;
      if (opening || useSelection) this.setQuery(this.inputEl.value, 0, true, useSelection ? from : 0);
    }
    this.inputEl.focus();
    this.inputEl.select();
  }

  close() {
    if (this.rootEl.hidden) return;
    this.rootEl.hidden = true;
    this.setQuery("", 0, false);
    this.editor.view.focus();
  }

  reset() {
    if (this.rootEl.hidden) return;
    this.setQuery(this.inputEl.value, 0, false);
  }

  private replace(all: boolean) {
    if (this.rootEl.hidden || this.row.hidden) return;
    const original = this.currentNote();
    if (!original) return;
    const count = replaceMatches(this.editor, this.replacement.value, all, original);
    if (count === null) {
      this.status.textContent = "No changes. Markdown can't preserve this edit.";
      return;
    }
    if (!count) return;
    this.refresh();
    if (all) {
      this.status.textContent = `Replaced ${count} ${count === 1 ? "match" : "matches"}`;
      this.editor.view.focus();
    } else this.scrollToActive();
  }

  step(delta: number) {
    const state = findPluginKey.getState(this.editor.state);
    if (!state || state.matches.length === 0) return;
    const nextIndex = (state.activeIndex + delta + state.matches.length) % state.matches.length;
    this.setQuery(state.query, nextIndex, true);
  }

  private setQuery(query: string, activeIndex: number, scroll: boolean, advanceFrom?: number) {
    const tr = this.editor.state.tr.setMeta(findPluginKey, { query, activeIndex, advanceFrom });
    this.editor.view.dispatch(tr);
    this.refresh();
    if (scroll) this.scrollToActive();
  }

  refresh() {
    if (this.rootEl.hidden) return;
    const state = findPluginKey.getState(this.editor.state);
    this.status.textContent = "";
    this.toggle.disabled = this.replacement.disabled = !this.editor.isEditable;
    this.replaceBtn.disabled = this.allBtn.disabled = !this.editor.isEditable || !state?.matches.length;
    if (!state || !state.query.trim()) {
      this.countEl.textContent = "";
      return;
    }
    if (state.matches.length === 0) {
      this.countEl.textContent = "0 / 0";
    } else {
      this.countEl.textContent = `${state.activeIndex + 1} / ${state.matches.length}`;
    }
  }

  private scrollToActive() {
    const activeEl = document.querySelector(".find-match-active") as HTMLElement | null;
    if (activeEl) {
      activeEl.scrollIntoView({ behavior: "smooth", block: "center" });
    }
  }
}
