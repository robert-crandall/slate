import { Extension } from "@tiptap/core";
import { closeHistory } from "@tiptap/pm/history";
import { Fragment, NodeRange, Slice, type Node, type Schema } from "@tiptap/pm/model";
import { NodeSelection, Plugin, Selection, TextSelection, type Transaction } from "@tiptap/pm/state";
import { isInTable } from "@tiptap/pm/tables";
import { parseFragment } from "../vendor/lydie-markdown/src/parse";

function structuredHTML(html: string) {
  if (!html) return false;
  const template = document.createElement("template");
  template.innerHTML = html;
  // Colorized source often comes wrapped in pre, code, div and span.
  return template.content.querySelector(
    "[data-pm-slice], h1,h2,h3,h4,h5,h6, ul,ol,li, table, a[href], img, blockquote, hr, strong,em,del,mark",
  ) !== null;
}

function hasMarkdown(doc: Node, text: string) {
  const explicitLink = text.includes("](") || text.includes("<");
  return doc.content.content.some(block => {
    if (block.type.name !== "paragraph") return block.type.name !== "rawBlock";
    return block.content.content.some(node => {
      if (node.type.name === "rawInline") return node.attrs.source.startsWith("![[");
      // Leave bare URLs in ordinary prose to TipTap, without trimming or joining lines.
      return !node.isText || node.marks.some(mark => mark.type.name !== "link" || explicitLink);
    });
  });
}

function markdownSlice(text: string, schema: Schema) {
  const parsed = parseFragment(text);
  if (!hasMarkdown(parsed.doc, text)) return null;
  const blocks = parsed.doc.content.content.map((block, index) => {
    try {
      const node = schema.nodeFromJSON(block.toJSON());
      node.check();
      return node;
    } catch (error) {
      // Markdown allows marks inside emphasis that TipTap excludes (notably inline code).
      const span = parsed.body.children?.[index];
      if (!(error instanceof RangeError) || !span) throw error;
      return schema.nodes.rawBlock.create({ source: text.slice(span.from, span.to) });
    }
  });
  const content = Fragment.fromArray(blocks);
  // Join prose to the surrounding text, but never peel a heading, list or table.
  const open = (node: Node | null) => node?.type === schema.nodes.paragraph ? 1 : 0;
  return new Slice(content, open(content.firstChild), open(content.lastChild));
}

function insertMarkdown(tr: Transaction, slice: Slice) {
  const { $from, empty, to } = tr.selection;
  const { nodes } = tr.doc.type.schema;
  if (empty && $from.depth >= 3 && $from.parent.type === nodes.paragraph && !$from.parent.content.size &&
      $from.node(-1).childCount === 1 && [nodes.listItem, nodes.taskItem].includes($from.node(-1).type)) {
    if (slice.content.childCount === 1 && slice.content.firstChild?.type === $from.node(-2).type) {
      slice = new Slice(slice.content, 2, 2);
    } else if (!slice.openStart || slice.content.childCount > 1) {
      // Lift the blank paragraph out of both the item and list before inserting blocks.
      tr.lift(new NodeRange($from, $from, $from.depth - 1), $from.depth - 3);
    }
  }
  tr.replaceSelection(slice);
  if (!(tr.selection instanceof NodeSelection)) return;

  // Selection.near can select either a pasted atom or its untouched neighbor.
  const end = tr.mapping.map(to);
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
          if (!data || data.files.length || isInTable(view.state)) return false;
          const text = data.getData("text/plain");
          if (!text) return false;
          const { schema, selection, storedMarks, tr } = view.state;
          const { $from } = selection;
          if (literal.has(slice) || $from.parent.type.spec.code) {
            tr.replaceSelection(slice);
          } else if ((storedMarks ?? $from.marks()).some(mark => mark.type.spec.code)) {
            tr.insertText(text.replace(/\r\n?/g, "\n"));
          } else {
            if (structuredHTML(data.getData("text/html"))) return false;
            try {
              const content = markdownSlice(text, schema);
              if (!content) return false;
              insertMarkdown(tr, content);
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
