import { Extension, isMarkActive } from "@tiptap/core";
import { closeHistory } from "@tiptap/pm/history";
import { NodeRange, Slice, type Schema } from "@tiptap/pm/model";
import { NodeSelection, Plugin, Selection, TextSelection, type Transaction } from "@tiptap/pm/state";
import { CellSelection, handlePaste as pasteCells, isInTable } from "@tiptap/pm/tables";
import { importDoc, normalizeForMarkdown } from "../vendor/lydie-markdown/src/normalize";
import { parseFragment, parseWikiTarget, type ParseResult } from "../vendor/lydie-markdown/src/parse";
import { serializeInline } from "../vendor/lydie-markdown/src/serialize";
import { wikiSyntax } from "../vendor/lydie-markdown/src/wiki";
import { linkDestination } from "./labeled-link";
import { normalizePastedTables } from "./table-controls";

export function clipboardEmbed(source: string) {
  const match = /^!\[\[((?:\\[^\[\r\n]|[^\[\]\\\r\n])+)\]\]$/.exec(source);
  if (!match) return false;
  const attrs = parseWikiTarget(match[1]);
  return attrs.target.trim() || attrs.heading?.trim() || attrs.blockId?.trim() ? attrs : false;
}

function htmlKind(html: string) {
  if (!html) return null;
  const template = document.createElement("template");
  template.innerHTML = html;
  // Internal slices and copied cells need ProseMirror's own paste handlers.
  if (template.content.querySelector("[data-pm-slice], table")) return "rich";
  // A pre/code wrapper often carries colorized source rather than inline code.
  if (template.content.querySelector("code:not(pre code)")) return "inlineCode";
  return template.content.querySelector(
    "h1,h2,h3,h4,h5,h6, ul,ol,li, a[href], img, blockquote, hr, strong,b,em,i,del,s,strike,mark",
  ) ? "rich" : null;
}

function isVSCodeSource(metadata: string) {
  if (!metadata) return false;
  try {
    const mode = JSON.parse(metadata)?.mode;
    return typeof mode === "string" && mode !== "" && mode !== "markdown" && mode !== "plaintext";
  } catch (error) {
    if (!(error instanceof SyntaxError)) throw error;
    console.warn("Invalid VS Code clipboard metadata", error);
    return false;
  }
}

function hasMarkdown({ doc, source: text, body }: ParseResult) {
  const explicitLink = text.includes("](") || text.includes("<");
  return doc.content.content.some((block, index) => {
    if (body.children?.[index].hints?.indented) return false;
    if (block.type.name !== "paragraph") return block.type.name !== "rawBlock";
    return block.content.content.some(node => {
      if (node.type.name === "rawInline") return node.attrs.source.startsWith("![[");
      // Leave bare URLs in ordinary prose to TipTap, without trimming or joining lines.
      return !node.isText || node.marks.some(mark => mark.type.name !== "link" || explicitLink);
    });
  });
}

function markdownSlice(text: string, schema: Schema) {
  const fragment = parseFragment(text);
  if (!hasMarkdown(fragment)) return null;
  const parsed = schema.nodeFromJSON(fragment.doc.toJSON());
  parsed.check();
  let { content } = parsed;
  // Only join paragraphs. Restore padding that Markdown trims between adjacent words.
  const first = content.firstChild;
  const openStart = first?.type === schema.nodes.paragraph && !/^[ \t]*\n/.test(text);
  const leading = /^[ \t]+/.exec(text)?.[0];
  if (openStart && leading) {
    content = content.replaceChild(0, first.copy(first.content.addToStart(schema.text(leading))));
  }
  const last = content.lastChild;
  const openEnd = last?.type === schema.nodes.paragraph && !/\n[ \t]*$/.test(text);
  const trailing = /[ \t]+$/.exec(text)?.[0];
  if (openEnd && trailing) {
    content = content.replaceChild(content.childCount - 1, last.copy(last.content.addToEnd(schema.text(trailing))));
  }
  return new Slice(content, Number(openStart), Number(openEnd));
}

function inlineTableSlice(slice: Slice, schema: Schema) {
  const block = slice.content.firstChild;
  if (slice.content.childCount !== 1 || !block ||
      ![schema.nodes.paragraph, schema.nodes.embed].includes(block.type)) return null;
  // Check the Markdown the cell will actually write. Wiki aliases and embeds escape their pipes.
  const cell = normalizeForMarkdown(importDoc(schema.nodes.tableCell.create(null, block)));
  const source = serializeInline(cell.firstChild!, { inTable: true, prefix: "", eol: "\n" });
  if (/(?:^|[^\\])(?:\\\\)*\|/.test(source)) return null;
  const content = block.type === schema.nodes.embed ? schema.nodeFromJSON(cell.toJSON()).content : slice.content;
  return new Slice(content, 1, 1);
}

function insertMarkdown(tr: Transaction, slice: Slice) {
  const { $from, $to } = tr.selection;
  const { nodes } = tr.doc.type.schema;
  const inItem = $from.sameParent($to) && $from.depth >= 3 && $from.parent.type === nodes.paragraph &&
    [nodes.listItem, nodes.taskItem].includes($from.node(-1).type);
  const first = slice.content.firstChild;
  if (inItem && slice.content.childCount === 1 && first?.type === nodes.embed) {
    tr.replaceSelectionWith(nodes.rawInline.create({ source: "!" + wikiSyntax(first) }), false);
    return;
  }
  if (inItem && !$from.parentOffset && !$from.index(-1) && (!slice.openStart || slice.content.childCount > 1)) {
    // Give a leading block its own item rather than leaving a blank paragraph above it.
    if ($to.parentOffset < $from.parent.content.size) {
      tr.deleteSelection().split($from.pos, 2);
      tr.setSelection(TextSelection.create(tr.doc, $from.pos));
    }
    const start = tr.selection.$from;
    if (slice.content.childCount === 1 && first?.type === $from.node(-2).type) {
      // Replace the item marker too, but join its children to the last pasted item.
      const step = tr.steps.length;
      tr.replace(start.before(-1), start.after(), new Slice(first.content, 0, 1));
      const end = tr.mapping.slice(step).map(start.after());
      tr.setSelection(Selection.near(tr.doc.resolve(end), -1));
      return;
    }
    // Lift the whole item so its children don't get a new, empty parent.
    tr.lift(new NodeRange(start, tr.doc.resolve(start.end(-1)), start.depth - 1), start.depth - 3);
  }
  const pasteStep = tr.steps.length;
  tr.replaceSelection(slice);
  if (tr.steps.length === pasteStep || (slice.openEnd && !(tr.selection instanceof NodeSelection))) return;

  // Fitting a closed block can move the insertion or reopen the following paragraph.
  let end: number | undefined;
  tr.mapping.maps[tr.steps.length - 1].forEach((_from, _to, _start, newTo) => { end ??= newTo; });
  if (end === undefined) return;
  const $end = tr.doc.resolve(end);
  if ($end.parent.isTextblock && !$end.parentOffset) end = $end.before();
  const before = Selection.findFrom(tr.doc.resolve(end), -1);
  if (before instanceof TextSelection) {
    tr.setSelection(before);
  } else {
    tr.insert(end, nodes.paragraph.create());
    tr.setSelection(TextSelection.create(tr.doc, end + 1));
  }
}

export const MarkdownPaste = Extension.create({
  name: "markdownPaste",
  // Handle literal paste before Link. Bare URLs still fall through to its paste handler.
  priority: 1100,
  dispatchTransaction({ transaction, next }) {
    // ProseMirror can group adjacent native clipboard edits into one undo step.
    const event = transaction.getMeta("uiEvent");
    if (event !== "cut" && event !== "paste") return next(transaction);
    next(closeHistory(transaction));
    this.editor.view.dispatch(closeHistory(this.editor.state.tr));
  },
  addProseMirrorPlugins() {
    const literal = new WeakSet<Slice>();
    return [new Plugin({
      props: {
        // ProseMirror only exposes the Match Style flag during clipboard parsing.
        transformPasted(slice, view, plain) {
          slice = normalizePastedTables(slice, view.state);
          if (plain) literal.add(slice);
          return slice;
        },
        handlePaste(view, event, slice) {
          const data = event.clipboardData;
          const { schema, selection, tr } = view.state;
          const first = slice.content.firstChild;
          const embed = slice.content.childCount === 1 && first?.type === schema.nodes.embed;
          if (!data || (data.files.length && !embed)) return false;
          const text = embed ? "!" + wikiSyntax(first) : data.getData("text/plain");
          if (!text) return false;
          const { $from, $to } = selection;
          const inTable = isInTable(view.state);
          if (first?.type.spec.tableRole) return false;
          if (inTable && !(selection instanceof TextSelection)) {
            if (!embed && !clipboardEmbed(text)) return false;
            if (selection instanceof CellSelection) {
              const fitted = embed && !literal.has(slice) ? inlineTableSlice(slice, schema) : null;
              // prosemirror-tables dispatches its own transaction without uiEvent=paste.
              view.dispatch(closeHistory(tr));
              const handled = pasteCells(view, event, fitted ?? slice);
              view.dispatch(closeHistory(view.state.tr));
              return handled;
            }
            if (!(selection instanceof NodeSelection && selection.node.isInline)) return false;
          }
          if (inTable && !$from.sameParent($to)) return false;
          const html = htmlKind(data.getData("text/html"));
          // Markdown code spans can't preserve line breaks or structured clipboard content.
          if (!html && !/[\r\n]/.test(text) && isMarkActive(view.state, "code")) {
            tr.insertText(text);
          } else if (literal.has(slice) || $from.parent.type.spec.code || html === "inlineCode") {
            tr.replaceSelection(slice);
          } else if (!html && selection.empty && $from.nodeBefore?.text?.endsWith("](") &&
                     text === text.trim() && linkDestination(text)) {
            // Keep a pasted destination editable until the closing parenthesis.
            tr.insertText(text.replaceAll(" ", "%20"));
          } else {
            if (!embed && (html === "rich" || isVSCodeSource(data.getData("vscode-editor-data")))) return false;
            try {
              // Fit a copied block embed just like its Markdown, including in lists and cells.
              let content = embed ? slice : markdownSlice(text.replace(/\r\n?/g, "\n"), schema);
              if (!content) return false;
              // A Markdown cell can only represent inline content in one paragraph.
              if (inTable) {
                content = [schema.nodes.tableCell, schema.nodes.tableHeader].includes($from.node(-1).type)
                  ? inlineTableSlice(content, schema) : null;
              }
              if (!content) {
                tr.insertText(text.replace(/\r\n?|\n/g, " "));
              } else {
                insertMarkdown(tr, content);
              }
            } catch (error) {
              if (!(error instanceof RangeError)) throw error;
              console.warn("Cannot insert Markdown with the current schema; using normal paste", error);
              return false;
            }
          }
          // uiEvent=paste would run TipTap's paste rules again on the parsed content.
          view.dispatch(closeHistory(tr).setMeta("paste", true).setMeta("preventAutolink", true).scrollIntoView());
          view.dispatch(closeHistory(view.state.tr));
          return true;
        },
      },
    })];
  },
});
