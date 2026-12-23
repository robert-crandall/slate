import "./theme.css";
import { Editor } from "@tiptap/core";
import { parse, save, extract } from "../vendor/lydie-markdown/src/index";
import type { ParseResult } from "../vendor/lydie-markdown/src/index";
import { buildExtensions, imageEmbedView } from "./extensions";
import { loadNoteContent } from "./load-note";
import { SlashMenuController } from "./slash-menu";
import type { WikiSuggestion } from "./wiki-link";
import { FindBarController } from "./find-bar";

declare global {
  interface Window {
    webkit?: {
      messageHandlers?: {
        notesBridge?: {
          postMessage: (msg: unknown) => void;
        };
      };
    };
    notesBridge?: NotesBridgeAPI;
  }
}

interface HeadingPayload {
  level: number;
  text: string;
  index: number;
}

interface NotesBridgeAPI {
  loadDocument: (payload: { markdown: string; path: string; readOnly: boolean; generation: number }) => void;
  setTheme: (payload: { theme: string; mode: string }) => void;
  setZoom: (zoom: number) => void;
  setReadOnly: (readOnly: boolean) => void;
  setWikiLinks: (payload: { notes: WikiSuggestion[] }) => void;
  refreshImageEmbeds: () => void;
  scrollToHeading: (index: number) => void;
  runFormatCommand: (cmd: string) => void;
  openFind: () => void;
  flushSave: (id: string) => void;
}

function postToSwift(payload: Record<string, unknown>) {
  window.webkit?.messageHandlers?.notesBridge?.postMessage(payload);
}

function countStats(markdown: string): { wordCount: number; lineCount: number } {
  const trimmed = markdown.trim();
  const wordCount = trimmed ? trimmed.split(/\s+/).length : 0;
  const lineCount = markdown ? markdown.split(/\r?\n/).length : 0;
  return { wordCount, lineCount };
}

function resolveVaultImageSrc(src: string, currentPath: string): string {
  if (!src) return src;
  if (/^(https?:|data:|notes-vault:)/i.test(src)) return src;
  const dir = currentPath.includes("/") ? currentPath.slice(0, currentPath.lastIndexOf("/") + 1) : "";
  const combined = src.startsWith("/") ? src.slice(1) : dir + src;
  return `notes-vault:///${encodeURI(combined)}`;
}

let currentPath = "";
let currentGeneration = -1;
let lastParse: ParseResult | null = null;
let isLoading = false;
let saveTimer: number | null = null;

const surface = document.getElementById("editor-surface")!;

const editor = new Editor({
  element: surface,
  editable: false,
  extensions: buildExtensions({
    onOpenWikiLink: (target, heading) => {
      postToSwift({ type: "openWikiLink", target, heading });
    },
    onOpenExternalLink: (href) => {
      postToSwift({ type: "openExternalURL", url: href });
    },
    onCopyText: (text) => {
      postToSwift({ type: "copyText", text });
    },
    resolveImageSrc: (src) => resolveVaultImageSrc(src, currentPath),
  }),
  editorProps: {
    handleClick(_view, _pos, event) {
      const target = event.target as HTMLElement | null;
      const anchor = target?.closest("a.md-link") as HTMLAnchorElement | null;
      if (anchor && anchor.href) {
        event.preventDefault();
        postToSwift({ type: "openExternalURL", url: anchor.getAttribute("href") || anchor.href });
        return true;
      }
      return false;
    },
  },
  onUpdate() {
    if (isLoading) return;
    if (saveTimer !== null) window.clearTimeout(saveTimer);
    saveTimer = window.setTimeout(emitSave, 220);
  },
});

const slashMenu = new SlashMenuController(editor);
const findBar = new FindBarController(editor);

function extractHeadings(parsed: ParseResult): HeadingPayload[] {
  const info = extract(parsed.source);
  return info.headings.map((h, index) => ({
    level: h.level,
    text: h.text,
    index,
  }));
}

function emitSave() {
  if (!lastParse) return;
  const result = save({
    original: lastParse,
    doc: editor.getJSON(),
  });
  lastParse = result.parse;
  const stats = countStats(result.source);
  postToSwift({
    type: "contentChanged",
    path: currentPath,
    generation: currentGeneration,
    markdown: result.source,
    headings: extractHeadings(result.parse),
    wordCount: stats.wordCount,
    lineCount: stats.lineCount,
  });
  saveTimer = null;
}

let imageRevision = 0;
const mountedEmbeds = new Set<() => void>();
const embed = imageEmbedView(target =>
  `notes-vault://embed/?generation=${currentGeneration}&revision=${imageRevision}&note=${encodeURIComponent(currentPath)}&target=${encodeURIComponent(target)}`,
  mountedEmbeds,
);
editor.view.setProps({ nodeViews: { ...editor.view.props.nodeViews, embed, rawInline: embed } });

function refreshImageEmbeds() {
  for (const refresh of mountedEmbeds) refresh();
}

window.notesBridge = {
  refreshImageEmbeds() {
    imageRevision++;
    refreshImageEmbeds();
  },
  loadDocument({ markdown, path, readOnly, generation }) {
    // A conflict copy changes the save destination, not the document or its undo stack.
    if (currentGeneration === generation) {
      currentPath = path;
      refreshImageEmbeds();
      return;
    }
    if (saveTimer !== null) {
      window.clearTimeout(saveTimer);
      emitSave();
    }
    slashMenu.reset();
    isLoading = true;
    currentPath = path;
    currentGeneration = generation;
    const parsed = parse(markdown);
    lastParse = parsed;
    editor.setEditable(!readOnly);
    loadNoteContent(editor, parsed);
    // ProseMirror may reuse identical nodes across notes with different image paths.
    refreshImageEmbeds();
    window.scrollTo({ top: 0 });
    isLoading = false;
    findBar.reset();

    const stats = countStats(markdown);
    postToSwift({
      type: "documentLoaded",
      path,
      generation,
      headings: extractHeadings(parsed),
      wordCount: stats.wordCount,
      lineCount: stats.lineCount,
    });
  },

  setTheme({ theme, mode }) {
    document.documentElement.dataset.theme = theme;
    document.documentElement.dataset.mode = mode;
  },

  setZoom(zoom) {
    document.documentElement.style.setProperty("--zoom", String(zoom));
  },

  setReadOnly(readOnly) {
    editor.setEditable(!readOnly, false);
    if (readOnly) slashMenu.reset();
  },

  setWikiLinks({ notes }) {
    slashMenu.setWikiLinks(notes);
  },

  scrollToHeading(index) {
    const headings = surface.querySelectorAll("h1, h2, h3, h4, h5, h6");
    const target = headings[index] as HTMLElement | undefined;
    if (target) {
      target.scrollIntoView({ behavior: "smooth", block: "start" });
    }
  },

  runFormatCommand(cmd) {
    if (!editor.isEditable) return;
    const chain = editor.chain().focus();
    switch (cmd) {
      case "bold": chain.toggleBold().run(); break;
      case "italic": chain.toggleItalic().run(); break;
      case "strike": chain.toggleStrike().run(); break;
      case "code": chain.toggleCode().run(); break;
      case "highlight": chain.toggleHighlight().run(); break;
      case "h1": chain.toggleHeading({ level: 1 }).run(); break;
      case "h2": chain.toggleHeading({ level: 2 }).run(); break;
      case "h3": chain.toggleHeading({ level: 3 }).run(); break;
      case "bulletList": chain.toggleBulletList().run(); break;
      case "orderedList": chain.toggleOrderedList().run(); break;
      case "taskList": chain.toggleTaskList().run(); break;
      case "blockquote": chain.toggleBlockquote().run(); break;
      case "codeBlock": chain.toggleCodeBlock().run(); break;
      case "table": chain.insertTable({ rows: 3, cols: 3, withHeaderRow: true }).run(); break;
      case "hr": chain.setHorizontalRule().run(); break;
      case "callout-note":
        chain.insertContent({
          type: "callout",
          attrs: { kind: "note", title: null, fold: null },
          content: [{ type: "paragraph" }],
        }).run();
        break;
    }
  },

  openFind() {
    findBar.open();
  },

  flushSave(id) {
    if (saveTimer !== null) {
      window.clearTimeout(saveTimer);
      emitSave();
    }
    postToSwift({ type: "flushed", id });
  },
};

postToSwift({ type: "ready" });
