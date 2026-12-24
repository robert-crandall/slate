import type { Editor } from "@tiptap/core";
import { openLinkEditor } from "./link-editor";
import { completeWikiLink, wikiTrigger, type WikiSuggestion } from "./wiki-link";

export interface SlashCommandItem {
  id: string;
  label: string;
  description: string;
  keywords: string[];
  shortcut?: string;
  run: (editor: Editor, range: { from: number; to: number }) => void;
}

export const SLASH_COMMANDS: SlashCommandItem[] = [
  {
    id: "h1",
    label: "Heading 1",
    description: "Top-level section title",
    keywords: ["h1", "heading", "title"],
    shortcut: "#",
    run: (editor, range) =>
      editor.chain().focus().deleteRange(range).setNode("heading", { level: 1 }).run(),
  },
  {
    id: "h2",
    label: "Heading 2",
    description: "Major section heading",
    keywords: ["h2", "heading", "subtitle"],
    shortcut: "##",
    run: (editor, range) =>
      editor.chain().focus().deleteRange(range).setNode("heading", { level: 2 }).run(),
  },
  {
    id: "h3",
    label: "Heading 3",
    description: "Subsection heading",
    keywords: ["h3", "heading"],
    shortcut: "###",
    run: (editor, range) =>
      editor.chain().focus().deleteRange(range).setNode("heading", { level: 3 }).run(),
  },
  {
    id: "bullet",
    label: "Bullet List",
    description: "Unordered list",
    keywords: ["ul", "bullet", "list"],
    shortcut: "-",
    run: (editor, range) =>
      editor.chain().focus().deleteRange(range).toggleBulletList().run(),
  },
  {
    id: "ordered",
    label: "Numbered List",
    description: "Ordered sequence",
    keywords: ["ol", "number", "ordered", "list"],
    shortcut: "1.",
    run: (editor, range) =>
      editor.chain().focus().deleteRange(range).toggleOrderedList().run(),
  },
  {
    id: "todo",
    label: "Checklist",
    description: "Interactive task list",
    keywords: ["todo", "task", "check", "checkbox"],
    shortcut: "[]",
    run: (editor, range) =>
      editor.chain().focus().deleteRange(range).toggleTaskList().run(),
  },
  {
    id: "link",
    label: "Link…",
    description: "Link text to a web page, note, or heading",
    keywords: ["link", "url"],
    shortcut: "⇧⌘K",
    run: openLinkEditor,
  },
  {
    id: "table",
    label: "Table",
    description: "3x3 table with header row",
    keywords: ["table", "grid"],
    run: (editor, range) =>
      editor
        .chain()
        .focus()
        .deleteRange(range)
        .insertTable({ rows: 3, cols: 3, withHeaderRow: true })
        .run(),
  },
  {
    id: "code",
    label: "Code Block",
    description: "Fenced code block",
    keywords: ["code", "fence", "snippet", "pre"],
    shortcut: "```",
    run: (editor, range) =>
      editor.chain().focus().deleteRange(range).toggleCodeBlock().run(),
  },
  {
    id: "quote",
    label: "Blockquote",
    description: "Quoted text",
    keywords: ["quote", "blockquote"],
    shortcut: ">",
    run: (editor, range) =>
      editor.chain().focus().deleteRange(range).toggleBlockquote().run(),
  },
  {
    id: "callout-note",
    label: "Note Alert",
    description: "Markdown [!NOTE] callout",
    keywords: ["note", "callout", "alert", "info"],
    run: (editor, range) =>
      editor
        .chain()
        .focus()
        .deleteRange(range)
        .insertContent({
          type: "callout",
          attrs: { kind: "note", title: null, fold: null },
          content: [{ type: "paragraph" }],
        })
        .run(),
  },
  {
    id: "callout-tip",
    label: "Tip Alert",
    description: "Markdown [!TIP] callout",
    keywords: ["tip", "callout", "alert", "hint"],
    run: (editor, range) =>
      editor
        .chain()
        .focus()
        .deleteRange(range)
        .insertContent({
          type: "callout",
          attrs: { kind: "tip", title: null, fold: null },
          content: [{ type: "paragraph" }],
        })
        .run(),
  },
  {
    id: "callout-warning",
    label: "Warning Alert",
    description: "Markdown [!WARNING] callout",
    keywords: ["warning", "warn", "callout", "alert", "caution"],
    run: (editor, range) =>
      editor
        .chain()
        .focus()
        .deleteRange(range)
        .insertContent({
          type: "callout",
          attrs: { kind: "warning", title: null, fold: null },
          content: [{ type: "paragraph" }],
        })
        .run(),
  },
  {
    id: "divider",
    label: "Divider",
    description: "Horizontal rule",
    keywords: ["hr", "divider", "rule", "line"],
    shortcut: "---",
    run: (editor, range) =>
      editor.chain().focus().deleteRange(range).setHorizontalRule().run(),
  },
];

type MenuItem = Pick<SlashCommandItem, "id" | "label" | "description" | "shortcut" | "run"> & {
  accessibleLabel?: string;
};

export class SlashMenuController {
  private editor: Editor;
  private el: HTMLDivElement;
  private announcement = document.createElement("div");
  private lastAnnouncement: { message: string; id?: string } = { message: "" };
  private isOpen = false;
  private activeIndex = 0;
  private filtered: MenuItem[] = [];
  private range: { from: number; to: number } | null = null;
  private notes: WikiSuggestion[] = [];
  private wikiStart: number | null = null;
  private dismissed = false;

  constructor(editor: Editor) {
    this.editor = editor;
    this.el = document.createElement("div");
    this.el.className = "slash-menu";
    this.el.setAttribute("role", "listbox");
    this.el.style.display = "none";
    // Keep one live region outside the popup so it also works when there are no options.
    this.announcement.className = "slash-announcement";
    this.announcement.setAttribute("aria-live", "polite");
    this.announcement.setAttribute("aria-atomic", "true");
    document.body.append(this.el, this.announcement);

    this.editor.on("transaction", ({ transaction }) => {
      if ((transaction.selectionSet || transaction.docChanged) && !transaction.getMeta("preventUpdate")) this.sync();
    });
    this.editor.on("blur", () => this.reset());

    document.addEventListener("keydown", (e) => this.handleKeyDown(e), true);
    document.addEventListener("mousedown", (e) => {
      if (this.isOpen && !this.el.contains(e.target as Node)) {
        this.reset();
      }
    });
  }

  setWikiLinks(notes: WikiSuggestion[]) {
    this.notes = notes;
    if (this.wikiStart !== null) this.sync();
  }

  private findSlashTrigger() {
    const { state } = this.editor;
    const { selection } = state;
    if (!selection.empty) return null;

    const $from = selection.$from;
    if ($from.parent.type.spec.code) return null;

    const textBefore = $from.parent.textBetween(0, $from.parentOffset, undefined, "\ufffc");
    const match = /(?:^|\s)\/([a-zA-Z0-9-]*)$/.exec(textBefore);
    if (!match) return null;

    const query = match[1];
    const slashOffset = textBefore.lastIndexOf("/");
    const from = $from.start() + slashOffset;
    const to = selection.from;
    return { query, range: { from, to } };
  }

  private sync() {
    if (!this.editor.isEditable || !this.editor.isFocused) return this.reset();
    const wiki = wikiTrigger(this.editor.state);
    if ((wiki?.range.from ?? null) !== this.wikiStart) {
      this.reset();
      this.wikiStart = wiki?.range.from ?? null;
    }
    if (this.dismissed) return;
    const trigger = wiki ?? this.findSlashTrigger();
    if (!trigger) {
      this.close();
      return;
    }

    const q = trigger.query.normalize().toLowerCase();
    const matches = wiki ? this.wikiMatches(q) : SLASH_COMMANDS.filter(
      (item) =>
        !q ||
        item.label.toLowerCase().includes(q) ||
        item.keywords.some((k) => k.includes(q)),
    );

    if (matches.length === 0) {
      this.close("No results");
      return;
    }

    this.el.setAttribute("aria-label", wiki ? "Wikilinks" : "Slash commands");
    if (wiki) this.activeIndex = 0;
    this.filtered = matches;
    this.range = trigger.range;
    if (this.activeIndex >= matches.length) this.activeIndex = 0;
    this.openAndPosition();
  }

  private wikiMatches(query: string): MenuItem[] {
    const exact: WikiSuggestion[] = [];
    const matches: WikiSuggestion[] = [];
    for (const note of this.notes) {
      if (query && note.title.normalize().toLowerCase() === query) exact.push(note);
      else if (matches.length < 20 && note.path.normalize().toLowerCase().includes(query)) matches.push(note);
      if (exact.length === 20 || (!query && matches.length === 20)) break;
    }
    const visible = [...exact, ...matches].slice(0, 20);
    const titles = visible.map(note => note.title.normalize().toLowerCase());
    return visible.map((note, i) => ({
      id: note.path,
      label: note.title,
      accessibleLabel: titles.indexOf(titles[i]) === titles.lastIndexOf(titles[i])
        ? note.title
        : `${note.title}, ${note.path.split("/").slice(0, -1).join("/") || "Vault root"}`,
      description: note.path,
      run: (editor) => {
        const tr = completeWikiLink(editor.state, note.target);
        if (tr) editor.view.dispatch(tr.scrollIntoView());
      },
    }));
  }

  private openAndPosition() {
    this.isOpen = true;
    this.render();
    this.el.style.display = "block";

    const coords = this.editor.view.coordsAtPos(this.editor.state.selection.from);
    const menuHeight = Math.min(this.el.offsetHeight || 280, 320);
    const spaceBelow = window.innerHeight - coords.bottom;
    const top =
      spaceBelow > menuHeight + 12
        ? coords.bottom + 6
        : Math.max(8, coords.top - menuHeight - 6);
    const left = Math.min(coords.left, window.innerWidth - 280);

    this.el.style.top = `${top}px`;
    this.el.style.left = `${Math.max(12, left)}px`;
  }

  private render() {
    this.el.replaceChildren();
    this.el.scrollTop = 0;
    this.filtered.forEach((item, index) => {
      const row = document.createElement("button");
      row.type = "button";
      row.className = "slash-item";
      row.setAttribute("role", "option");
      row.setAttribute("aria-label", item.accessibleLabel ?? item.label);
      const main = document.createElement("span");
      main.className = "slash-item-main";
      const label = document.createElement("span");
      label.className = "slash-item-label";
      label.textContent = item.label;
      const description = document.createElement("span");
      description.className = "slash-item-desc";
      description.textContent = item.description;
      main.append(label, description);
      row.append(main);
      if (item.shortcut) {
        const key = document.createElement("span");
        key.className = "slash-item-key";
        key.textContent = item.shortcut;
        row.append(key);
      }
      row.addEventListener("mouseenter", () => {
        this.activeIndex = index;
        this.updateSelection();
      });
      row.addEventListener("mousedown", (e) => {
        if (e.button !== 0) return;
        e.preventDefault();
        this.execute(item);
      });
      this.el.appendChild(row);
    });
    this.updateSelection(false);
  }

  private updateSelection(scroll = true) {
    const active = this.el.children[this.activeIndex];
    for (const row of this.el.children) {
      const selected = row === active;
      row.classList.toggle("is-active", selected);
      if (row.ariaSelected !== String(selected)) row.setAttribute("aria-selected", String(selected));
    }
    if (scroll) active.scrollIntoView({ block: "nearest" });
    this.announce(active.ariaLabel!, this.filtered[this.activeIndex].id);
  }

  private announce(message: string, id?: string) {
    if (this.lastAnnouncement.id === id && this.lastAnnouncement.message === message) return;
    this.lastAnnouncement = { message, id };
    this.announcement.textContent = message;
  }

  private execute(item: MenuItem) {
    if (!this.range || !this.editor.isEditable || !this.editor.isFocused ||
        !this.filtered.includes(item)) return;
    const range = this.range;
    this.reset();
    item.run(this.editor, range);
  }

  private handleKeyDown(e: KeyboardEvent) {
    if (!this.editor.isFocused || !this.editor.isEditable || e.isComposing ||
        !this.editor.view.dom.contains(e.target as Node)) return;
    if (!this.isOpen) {
      // Clear the live region but remember the empty result until matches change.
      if (e.key === "Escape") this.announcement.textContent = "";
      return;
    }
    if (e.key === "ArrowDown") {
      e.preventDefault();
      e.stopPropagation();
      this.activeIndex = (this.activeIndex + 1) % this.filtered.length;
      this.updateSelection();
    } else if (e.key === "ArrowUp") {
      e.preventDefault();
      e.stopPropagation();
      this.activeIndex = (this.activeIndex - 1 + this.filtered.length) % this.filtered.length;
      this.updateSelection();
    } else if (e.key === "Enter" || (this.wikiStart !== null && e.key === "Tab" && !e.shiftKey)) {
      e.preventDefault();
      e.stopPropagation();
      const item = this.filtered[this.activeIndex];
      if (item) this.execute(item);
    } else if (e.key === "Escape") {
      e.preventDefault();
      e.stopPropagation();
      this.dismissed = this.wikiStart !== null;
      this.close();
    }
  }

  reset() {
    this.wikiStart = null;
    this.dismissed = false;
    this.close();
  }

  private close(message = "") {
    this.announce(message);
    if (!this.isOpen) return;
    this.isOpen = false;
    this.range = null;
    this.filtered = [];
    this.activeIndex = 0;
    this.el.style.display = "none";
    this.el.replaceChildren();
  }
}
