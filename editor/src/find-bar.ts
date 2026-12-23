import { Extension } from "@tiptap/core";
import type { Editor } from "@tiptap/core";
import { Plugin, PluginKey } from "@tiptap/pm/state";
import { Decoration, DecorationSet } from "@tiptap/pm/view";
import type { Node as PMNode } from "@tiptap/pm/model";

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

function computeMatches(doc: PMNode, query: string): MatchRange[] {
  const needle = query.trim().toLowerCase();
  if (!needle) return [];
  const matches: MatchRange[] = [];
  doc.descendants((node, pos) => {
    if (!node.isText || !node.text) return;
    const haystack = node.text.toLowerCase();
    let idx = haystack.indexOf(needle);
    while (idx !== -1) {
      matches.push({ from: pos + idx, to: pos + idx + needle.length });
      idx = haystack.indexOf(needle, idx + Math.max(1, needle.length));
    }
  });
  return matches;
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
              | { query?: string; activeIndex?: number }
              | undefined;
            if (!meta && !tr.docChanged) return prev;

            const query = meta?.query !== undefined ? meta.query : prev.query;
            const matches = computeMatches(tr.doc, query);
            let activeIndex = meta?.activeIndex !== undefined ? meta.activeIndex : prev.activeIndex;
            if (matches.length === 0) {
              activeIndex = 0;
            } else {
              activeIndex = ((activeIndex % matches.length) + matches.length) % matches.length;
            }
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
  private editor: Editor;
  private rootEl: HTMLDivElement;
  private inputEl: HTMLInputElement;
  private countEl: HTMLSpanElement;
  private isOpen = false;

  constructor(editor: Editor) {
    this.editor = editor;
    this.rootEl = document.createElement("div");
    this.rootEl.className = "find-bar";
    this.rootEl.hidden = true;

    this.inputEl = document.createElement("input");
    this.inputEl.type = "text";
    this.inputEl.className = "find-input";
    this.inputEl.placeholder = "Find in note…";
    this.inputEl.setAttribute("aria-label", "Find in note");

    this.countEl = document.createElement("span");
    this.countEl.className = "find-count";

    const prevBtn = this.makeButton("↑", "Previous match (Shift+Enter)", () => this.step(-1));
    const nextBtn = this.makeButton("↓", "Next match (Enter)", () => this.step(1));
    const closeBtn = this.makeButton("×", "Close (Esc)", () => this.close());

    this.rootEl.append(this.inputEl, this.countEl, prevBtn, nextBtn, closeBtn);
    document.body.appendChild(this.rootEl);

    this.inputEl.addEventListener("input", () => {
      this.setQuery(this.inputEl.value, 0, true);
    });

    this.inputEl.addEventListener("keydown", (e) => {
      if (e.key === "Escape") {
        e.preventDefault();
        this.close();
      } else if (e.key === "Enter") {
        e.preventDefault();
        this.step(e.shiftKey ? -1 : 1);
      }
    });

    window.addEventListener("keydown", (e) => {
      if ((e.metaKey || e.ctrlKey) && !e.shiftKey && e.key.toLowerCase() === "f") {
        e.preventDefault();
        this.open();
      }
    });
  }

  private makeButton(label: string, title: string, onClick: () => void): HTMLButtonElement {
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "find-btn";
    btn.textContent = label;
    btn.title = title;
    btn.addEventListener("click", onClick);
    return btn;
  }

  open() {
    this.isOpen = true;
    this.rootEl.hidden = false;
    const { from, to } = this.editor.state.selection;
    if (to > from && to - from < 80) {
      const selected = this.editor.state.doc.textBetween(from, to, " ", () => "").trim();
      if (selected && !selected.includes("\n")) {
        this.inputEl.value = selected;
        this.setQuery(selected, 0, false);
      }
    }
    this.inputEl.focus();
    this.inputEl.select();
    this.refreshCount();
  }

  close() {
    if (!this.isOpen) return;
    this.isOpen = false;
    this.rootEl.hidden = true;
    this.setQuery("", 0, false);
    this.editor.commands.focus();
  }

  reset() {
    if (!this.isOpen) return;
    this.setQuery(this.inputEl.value, 0, false);
  }

  step(delta: number) {
    const state = findPluginKey.getState(this.editor.state);
    if (!state || state.matches.length === 0) return;
    const nextIndex = (state.activeIndex + delta + state.matches.length) % state.matches.length;
    this.setQuery(state.query, nextIndex, true);
  }

  private setQuery(query: string, activeIndex: number, scroll: boolean) {
    const tr = this.editor.state.tr.setMeta(findPluginKey, { query, activeIndex });
    this.editor.view.dispatch(tr);
    this.refreshCount();
    if (scroll) this.scrollToActive();
  }

  private refreshCount() {
    const state = findPluginKey.getState(this.editor.state);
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
