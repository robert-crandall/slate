import "./theme.css";
import { Editor, type JSONContent } from "@tiptap/core";
import { closeHistory } from "@tiptap/pm/history";
import { Selection } from "@tiptap/pm/state";
import { parse, save, extract, headingText } from "../vendor/lydie-markdown/src/index";
import type { ParseResult } from "../vendor/lydie-markdown/src/index";
import { buildExtensions, imageEmbedView } from "./extensions";
import { loadNoteContent } from "./load-note";
import { renderProperties } from "./properties";
import { SlashMenuController } from "./slash-menu";
import { runTableCommand, tableTarget } from "./table-controls";
import type { WikiSuggestion } from "./wiki-link";
import { FindBarController } from "./find-bar";
import { closeLinkEditor, openLinkEditor } from "./link-editor";
import { closeLanguagePicker } from "./code-language";
import { refreshCodeSyntax } from "./code-syntax";
import { escapeImagePercents, imageFiles, insertImages, type DropPoint } from "./image-insertion";

declare global {
  interface Window {
    webkit?: {
      messageHandlers?: {
        notesBridge?: {
          postMessage: (msg: unknown) => void;
        };
        saveImages?: {
          postMessage: (msg: unknown) => Promise<string[] | null>;
        };
      };
    };
    notesBridge?: NotesBridgeAPI;
  }
}

interface IndexedHeading {
  level: number;
  text: string;
  slugText: string;
}

interface NotesBridgeAPI {
  printSnapshot: (path: string, generation: number) => JSONContent | null;
  renderPrint: (payload: { path: string; generation: number } & ({ doc: JSONContent } | { markdown: string })) => Promise<void>;
  dropImages: (drop: DropPoint & { token: string; path: string; generation: number }) => Promise<void>;
  loadDocument: (payload: { markdown: string; path: string; readOnly: boolean; generation: number; propertiesExpanded: boolean }) => void;
  applyLinkEdits: (payload: { markdown: string; path: string; generation: number }) => void;
  setTheme: (payload: { theme: string; mode: string }) => void;
  setZoom: (zoom: number) => void;
  setReadOnly: (readOnly: boolean, finishingEdits?: boolean) => void;
  setWikiLinks: (payload: { notes: WikiSuggestion[] }) => void;
  refreshImageEmbeds: () => void;
  scrollToHeading: (target: number | { heading: string; preferSlug: boolean; path: string; generation: number }) => void;
  runFormatCommand: (cmd: string) => void;
  runTableCommand: (request: { command: string; path: string; generation: number; id: string }) => void;
  openFind: (withReplace?: boolean) => void;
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
  const dir = currentPath.split("/").slice(0, -1).map(part => encodeURIComponent(part) + "/").join("");
  // A literal percent in an existing link must not prevent decoding the note folder.
  const target = escapeImagePercents(src);
  const combined = target.startsWith("/") ? target.slice(1) : dir + target;
  return `notes-vault:///${encodeURI(combined)}`;
}

let currentPath = "";
let currentGeneration = -1;
let lastParse: ParseResult | null = null;
let indexedHeadings: IndexedHeading[] = [];
let isLoading = false;
let saveTimer: number | null = null;
let imageSession = 0;
const pendingImages = new Set<Promise<void>>();
const mountedEmbeds = new Set<() => void>();

function saveImages(input: File[] | string, point?: DropPoint) {
  const session = imageSession;
  const source = { path: currentPath, generation: currentGeneration };
  const pending = insertImages(editor.view, input, point, async payload => {
    if (imageSession !== session) return null;
    const handler = window.webkit?.messageHandlers?.saveImages;
    if (!handler) throw new Error("Image storage is unavailable.");
    const paths = await handler.postMessage({ ...source, ...payload });
    return imageSession === session ? paths : null;
  }).catch(error => {
    if (imageSession === session) postToSwift({ type: "imageError", ...source, details: String(error) });
  });
  pendingImages.add(pending);
  return pending.finally(() => pendingImages.delete(pending));
}

const surface = document.getElementById("editor-surface")!;
const properties = document.querySelector<HTMLDetailsElement>(".note-properties")!;
const editProperties = properties.querySelector("button")!;
properties.addEventListener("toggle", () => {
  postToSwift({ type: "propertiesExpanded", expanded: properties.open, path: currentPath, generation: currentGeneration });
});
editProperties.addEventListener("click", () => {
  postToSwift({ type: "editProperties", path: currentPath, generation: currentGeneration });
});

function handleLink(event: MouseEvent) {
  if (!(event.target instanceof Element)) return false;
  const link = event.target.closest("a.md-link, span.wiki-link");
  if (!link) return false;
  event.preventDefault();
  // ProseMirror handles single mouse clicks on mouseup. Only keyboard/assistive clicks need dispatch here.
  if (event.type === "click" && event.detail !== 0) return true;

  const source = { path: currentPath, generation: currentGeneration };
  const wiki = link.getAttribute("data-wiki-link");
  if (wiki !== null) {
    postToSwift({ type: "openWikiLink", target: wiki, heading: link.getAttribute("heading"), ...source });
  } else {
    const target = link.getAttribute("href");
    if (target) postToSwift({ type: "openMarkdownLink", target, ...source });
  }
  return true;
}

const editor = new Editor({
  element: surface,
  editable: false,
  extensions: buildExtensions({
    onCopyText: (text) => {
      postToSwift({ type: "copyText", text });
    },
    resolveImageSrc: (src) => resolveVaultImageSrc(src, currentPath),
    mountedEmbeds,
  }),
  editorProps: {
    handleClick(_view, _pos, event) {
      return handleLink(event);
    },
    handleDOMEvents: {
      paste(view, event) {
        const data = event.clipboardData;
        if (!data || !view.editable) return false;
        const files = imageFiles(data);
        if (!files.length) return false;
        const html = document.createElement("template");
        html.innerHTML = data.getData("text/html");
        if (html.content.querySelector("[data-pm-slice]")) return false;
        html.content.querySelectorAll("style,script,title,noscript").forEach(node => node.remove());
        const text = data.getData("text/plain");
        const richText = html.content.textContent?.trim();
        if (text || richText) {
          event.preventDefault();
          // Keep ProseMirror's plain-paste and code handling; remove only the image preview.
          html.content.querySelectorAll("img").forEach(node => node.remove());
          const clipboardData = new DataTransfer();
          clipboardData.setData("text/plain", text);
          if (richText) clipboardData.setData("text/html", html.innerHTML);
          const metadata = data.getData("vscode-editor-data");
          if (metadata) clipboardData.setData("vscode-editor-data", metadata);
          view.dispatchEvent(new ClipboardEvent("paste", { clipboardData, cancelable: true }));
          return true;
        }
        event.preventDefault();
        void saveImages(files);
        return true;
      },
      drop(view, event) {
        if (!view.editable || view.dragging || !event.dataTransfer) return false;
        const files = imageFiles(event.dataTransfer);
        if (!files.length) return false;
        event.preventDefault();
        void saveImages(files, { left: event.clientX, top: event.clientY });
        return true;
      },
      click(_view, event) {
        return handleLink(event);
      },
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

let lastTableID: string | undefined;
function reportTableSelection(force = false) {
  if (isLoading) return;
  const target = tableTarget(editor);
  if (!force && target?.id === lastTableID) return;
  lastTableID = target?.id;
  const rect = target?.rect;
  postToSwift({
    type: "tableSelection", path: currentPath, generation: currentGeneration, id: target?.id ?? null,
    includesHeader: rect?.top === 0,
    rows: rect ? rect.bottom - rect.top : 0,
    columns: rect ? rect.right - rect.left : 0,
  });
}
editor.on("transaction", () => reportTableSelection());

// Markdown flattens table cells to inline content, even if the editor shows a heading.
const headingSelector = ":is(h1, h2, h3, h4, h5, h6):not(table *)";

function indexHeadings(parsed: ParseResult) {
  // A definition can change an earlier heading without changing its live or spliced nodes.
  const { doc, referenceLabels } = extract(parsed.source);
  function collect(root: ParseResult["doc"]) {
    const headings: IndexedHeading[] = [];
    root.descendants(node => {
      if (node.type.name !== "heading") return !node.isTextblock && node.type.name !== "table";
      const { text, slugText } = headingText(node, referenceLabels);
      headings.push({ level: node.attrs.level, text: text.trim(), slugText });
      return false;
    });
    return headings;
  }
  indexedHeadings = collect(doc);
  // An unverified save can reparse into different blocks. Keep indices aligned with the editor.
  if (indexedHeadings.length !== surface.querySelectorAll(headingSelector).length) {
    indexedHeadings = collect(editor.state.doc);
  }
  return indexedHeadings.map(({ level, text }, index) => ({ level, text, index }));
}

function flushPendingSave() {
  if (saveTimer === null) return;
  window.clearTimeout(saveTimer);
  emitSave();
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
    verified: result.verified,
    headings: indexHeadings(result.parse),
    wordCount: stats.wordCount,
    lineCount: stats.lineCount,
  });
  saveTimer = null;
}

let imageRevision = 0;
const embed = imageEmbedView(target =>
  `notes-vault://embed/?generation=${currentGeneration}&revision=${imageRevision}&note=${encodeURIComponent(currentPath)}&target=${encodeURIComponent(target)}`,
  mountedEmbeds,
);
editor.view.setProps({ nodeViews: { ...editor.view.props.nodeViews, embed, rawInline: embed } });

function refreshImageEmbeds() {
  for (const refresh of mountedEmbeds) refresh();
}

function linkedHeadingIndex(heading: string, preferSlug: boolean) {
  const key = heading.trim().toLowerCase();
  if (!key) return -1;
  // A paste can introduce new reference definitions before the debounced save.
  flushPendingSave();
  const exact = indexedHeadings.findIndex(name => name.text.toLowerCase() === key);
  if (!preferSlug && exact !== -1) return exact;

  // GitHub drops punctuation and numbers duplicate anchors in document order.
  const used = new Set<string>();
  const slugIndex = indexedHeadings.findIndex(({ slugText }) => {
    const base = slugText.toLowerCase().replace(/[^\p{L}\p{M}\p{Nd}\p{Nl}\p{Pc} -]/gu, "").replaceAll(" ", "-");
    let slug = base;
    for (let n = 1; used.has(slug); n++) slug = base + "-" + n;
    used.add(slug);
    return slug === key;
  });
  return slugIndex === -1 ? exact : slugIndex;
}

window.notesBridge = {
  printSnapshot(path, generation) {
    if (isLoading || path !== currentPath || generation !== currentGeneration) return null;
    return editor.getJSON();
  },
  async renderPrint(payload) {
    if (location.search !== "?print") throw new Error("Expected an isolated print view");
    currentPath = payload.path;
    currentGeneration = payload.generation;
    document.documentElement.dataset.mode = "light";
    document.documentElement.dataset.print = "";
    const doc: JSONContent = "doc" in payload ? payload.doc : parse(payload.markdown).doc.toJSON();
    // A rich snapshot can already include an empty paragraph for typing after the last block.
    const last = doc.content?.at(-1);
    if (doc.content && doc.content.length > 1 && last?.type === "paragraph" && !last.content?.length) {
      doc.content.pop();
    }
    // Don't auto-link text or add an empty typing paragraph on a new page.
    editor.chain().setMeta("preventAutolink", true).setMeta("skipTrailingNode", true)
      .setContent(doc, { emitUpdate: false, errorOnInvalidContent: true }).run();
    refreshCodeSyntax(editor.view);

    // Broken images reject individually. A stalled remote image must not hold the dialog open.
    const pending = new Set(surface.querySelectorAll<HTMLImageElement>("img[src]"));
    const decodes = Array.from(pending, async image => {
      // Use alt text instead of the editor's editable wiki embed fallback.
      image.onerror = null;
      await image.decode();
      pending.delete(image);
    });
    await Promise.race([
      Promise.allSettled(decodes),
      new Promise(resolve => setTimeout(resolve, 5000)),
    ]);
    for (const image of pending) image.replaceWith(image.alt);
  },
  async dropImages(drop) {
    if (drop.path !== currentPath || drop.generation !== currentGeneration) return;
    await saveImages(drop.token, drop);
  },
  refreshImageEmbeds() {
    imageRevision++;
    refreshImageEmbeds();
  },
  applyLinkEdits({ markdown, path, generation }) {
    if (generation !== currentGeneration) return;
    const parsed = parse(markdown);
    isLoading = true;
    try {
      currentPath = path;
      closeLinkEditor();
      slashMenu.reset();
      loadNoteContent(editor, parsed, true);
      renderProperties(properties, parsed);
      findBar.reset();
      lastParse = parsed;
    } finally {
      isLoading = false;
    }
    reportTableSelection(true);
    refreshImageEmbeds();
    postToSwift({ type: "documentLoaded", path, generation, headings: indexHeadings(parsed), ...countStats(markdown) });
  },
  loadDocument({ markdown, path, readOnly, generation, propertiesExpanded }) {
    imageSession++;
    editProperties.disabled = readOnly;
    if (currentGeneration === -1) properties.open = propertiesExpanded;
    closeLinkEditor();
    closeLanguagePicker();
    // A conflict copy changes the save destination, not the document or its undo stack.
    if (currentGeneration === generation) {
      currentPath = path;
      editor.setEditable(!readOnly, false);
      findBar.refresh();
      reportTableSelection(true);
      refreshImageEmbeds();
      return;
    }
    flushPendingSave();
    slashMenu.reset();
    isLoading = true;
    currentPath = path;
    currentGeneration = generation;
    const parsed = parse(markdown);
    lastParse = parsed;
    editor.setEditable(!readOnly);
    loadNoteContent(editor, parsed);
    renderProperties(properties, parsed);
    // ProseMirror may reuse identical nodes across notes with different image paths.
    refreshImageEmbeds();
    window.scrollTo({ top: 0 });
    isLoading = false;
    findBar.reset();
    reportTableSelection(true);

    const stats = countStats(markdown);
    postToSwift({
      type: "documentLoaded",
      path,
      generation,
      headings: indexHeadings(parsed),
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

  setReadOnly(readOnly, finishingEdits) {
    editProperties.disabled = readOnly;
    if (readOnly && !finishingEdits) imageSession++;
    editor.setEditable(!readOnly, false);
    findBar.refresh();
    reportTableSelection(true);
    if (readOnly) {
      slashMenu.reset();
      closeLinkEditor();
    }
  },

  setWikiLinks({ notes }) {
    slashMenu.setWikiLinks(notes);
  },

  scrollToHeading(request) {
    const linked = typeof request !== "number";
    if (linked && (request.path !== currentPath || request.generation !== currentGeneration)) return;
    const headings = surface.querySelectorAll(headingSelector);
    const index = linked ? linkedHeadingIndex(request.heading, request.preferSlug) : request;
    const target = headings[index];
    if (linked) {
      const { doc, tr } = editor.state;
      const pos = target ? editor.view.posAtDOM(target, 0) : 0;
      const cursor = Selection.findFrom(doc.resolve(pos), 1, true);
      if (cursor) tr.setSelection(cursor);
      // Keep typing after the jump separate from recent edits to the same heading.
      editor.view.dispatch(closeHistory(tr));
    }
    if (target) {
      target.scrollIntoView({ behavior: linked ? "instant" : "smooth", block: "start" });
    } else if (linked) {
      window.scrollTo({ top: 0 });
    }
  },

  runTableCommand({ command, path, generation, id }) {
    if (path !== currentPath || generation !== currentGeneration || !id || isLoading) return;
    if (runTableCommand(editor, command, id)) editor.view.focus();
  },

  runFormatCommand(cmd) {
    if (!editor.isEditable) return;
    if (cmd === "link") return openLinkEditor(editor);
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

  openFind(withReplace) {
    findBar.open(withReplace);
  },

  flushSave(id) {
    const finish = () => {
      flushPendingSave();
      postToSwift({ type: "flushed", id });
    };
    // Quit can arrive before FileReader or the native save has produced a transaction.
    if (pendingImages.size) void Promise.all(pendingImages).then(finish);
    else finish();
  },
};

postToSwift({ type: "ready" });
