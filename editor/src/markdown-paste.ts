import { Extension, isMarkActive } from "@tiptap/core";
import { closeHistory } from "@tiptap/pm/history";
import { NodeRange, Slice, type Schema } from "@tiptap/pm/model";
import { NodeSelection, Plugin, Selection, TextSelection, type Transaction } from "@tiptap/pm/state";
import { isInTable } from "@tiptap/pm/tables";
import { importDoc, normalizeForMarkdown } from "../vendor/lydie-markdown/src/normalize";
import { parseFragment, type ParseResult } from "../vendor/lydie-markdown/src/parse";
import { serializeInline } from "../vendor/lydie-markdown/src/serialize";

function htmlKind(html: string) {
  if (!html) return null;
  const template = document.createElement("template");
  template.innerHTML = html;
  // Colorized source often comes wrapped in pre, code, div and span.
  if (template.content.querySelector("p code")) return "inlineCode";
  return template.content.querySelector(
    "[data-pm-slice], h1,h2,h3,h4,h5,h6, ul,ol,li, table, a[href], img, blockquote, hr, strong,b,em,i,del,s,strike,mark",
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
  const openStart = first?.type === schema.nodes.paragraph && !/^[ \t]*\n[ \t]*\n/.test(text);
  const leading = /^[ \t]+/.exec(text)?.[0];
  if (openStart && leading) {
    content = content.replaceChild(0, first.copy(first.content.addToStart(schema.text(leading))));
  }
  const last = content.lastChild;
  const openEnd = last?.type === schema.nodes.paragraph && !/\n[ \t]*\n[ \t]*$/.test(text);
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
  if ($from.sameParent($to) && !$from.parentOffset && $from.depth >= 3 && !$from.index(-1) &&
      $from.parent.type === nodes.paragraph && [nodes.listItem, nodes.taskItem].includes($from.node(-1).type) &&
      (!slice.openStart || slice.content.childCount > 1)) {
    // Give a leading block its own item rather than leaving a blank paragraph above it.
    if ($to.parentOffset < $from.parent.content.size) {
      tr.deleteSelection().split($from.pos, 2);
      tr.setSelection(TextSelection.create(tr.doc, $from.pos));
    }
    if (slice.content.childCount === 1 && slice.content.firstChild?.type === $from.node(-2).type) {
      slice = new Slice(slice.content, 2, 2);
    } else {
      // Lift the whole item so its children don't get a new, empty parent.
      const start = tr.selection.$from;
      tr.lift(new NodeRange(start, tr.doc.resolve(start.end(-1)), start.depth - 1), start.depth - 3);
    }
  }
  const { to } = tr.selection;
  const pasteStep = tr.steps.length;
  tr.replaceSelection(slice);
  if (!(tr.selection instanceof NodeSelection) && (slice.openEnd || !slice.content.lastChild?.isTextblock)) return;

  // Selection.near can select the untouched block after the paste.
  const end = tr.mapping.slice(pasteStep).map(to);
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
  addProseMirrorPlugins() {
    const literal = new WeakSet<Slice>();
    return [new Plugin({
      props: {
        // ProseMirror only exposes the Match Style flag during clipboard parsing.
        transformPasted(slice, _view, plain) {
          if (plain) literal.add(slice);
          return slice;
        },
        handlePaste(view, event, slice) {
          const data = event.clipboardData;
          if (!data || data.files.length) return false;
          const text = data.getData("text/plain");
          if (!text) return false;
          const { schema, selection, tr } = view.state;
          const { $from, $to } = selection;
          const inTable = isInTable(view.state);
          if (inTable && (!(selection instanceof TextSelection) || !$from.sameParent($to))) return false;
          const html = htmlKind(data.getData("text/html"));
          if (isMarkActive(view.state, "code")) {
            tr.insertText(text.replace(/\r\n?/g, "\n"));
          } else if (literal.has(slice) || $from.parent.type.spec.code || html === "inlineCode") {
            tr.replaceSelection(slice);
          } else {
            if (html === "rich") return false;
            if (isVSCodeSource(data.getData("vscode-editor-data"))) return false;
            try {
              let content = markdownSlice(text.replace(/\r\n?/g, "\n"), schema);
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
