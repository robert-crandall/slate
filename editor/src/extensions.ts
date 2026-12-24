import { Extension, InputRule, Node, combineTransactionSteps, findParentNodeClosestToPos, getChangedRanges, getMarkRange, mergeAttributes, type Attribute, type Attributes } from "@tiptap/core";
import { DOMSerializer, NodeRange, type Node as PMNode } from "@tiptap/pm/model";
import type { NodeViewConstructor } from "@tiptap/pm/view";
import { Plugin, PluginKey, type Transaction } from "@tiptap/pm/state";
import { canJoin } from "@tiptap/pm/transform";
import StarterKit from "@tiptap/starter-kit";
import Code from "@tiptap/extension-code";
import CodeBlock from "@tiptap/extension-code-block";
import Highlight from "@tiptap/extension-highlight";
import Image from "@tiptap/extension-image";
import { LabeledLink, Unlinked } from "./labeled-link";
import Placeholder from "@tiptap/extension-placeholder";
import { TableRow, TableHeader, TableCell } from "@tiptap/extension-table";
import { MarkdownTable } from "./table-controls";
import TaskList from "@tiptap/extension-task-list";
import TaskItem from "@tiptap/extension-task-item";
import { FindHighlightExtension } from "./find-bar";
import { closeLanguagePicker, languageBlockAt, openLanguagePicker } from "./code-language";
import { codeSyntaxPlugin, codeTag } from "./code-syntax";
import { clipboardEmbed, MarkdownPaste } from "./markdown-paste";
import { preventWikiAutolink, wikiLinkInputRule } from "./wiki-link";
import { wikiSyntax } from "../vendor/lydie-markdown/src/wiki";
import { parseWikiTarget } from "../vendor/lydie-markdown/src/parse";
import { asParagraph, importDoc, taskFromBullet } from "../vendor/lydie-markdown/src/normalize";
import { serializeInline } from "../vendor/lydie-markdown/src/serialize";

export interface EditorCallbacks {
  onCopyText: (text: string) => void;
  resolveImageSrc: (src: string) => string;
  mountedEmbeds?: Set<() => void>;
}

// A bare checkbox is editable text. Once edited, retyping it must not revive the parser's hint.
export const checkboxProvenance = new Plugin({
  appendTransaction(transactions, previous, state) {
    const changes = transactions.length === 1 ? transactions[0] : combineTransactionSteps(previous.doc, [...transactions]);
    const tr = state.tr;
    for (const { newRange } of getChangedRanges(changes)) {
      state.doc.nodesBetween(newRange.from, newRange.to, (node, pos) => {
        if (node.type === state.schema.nodes.listItem && node.attrs.markdownCheckbox && !taskFromBullet(node)) {
          tr.setNodeAttribute(pos, "markdownCheckbox", null);
        }
      });
    }
    return tr.docChanged ? tr : null;
  },
});

const ChecklistTaskItem = TaskItem.extend({
  addProseMirrorPlugins() {
    return [...(this.parent?.() ?? []), checkboxProvenance];
  },
  addGlobalAttributes() {
    return [{
      types: ["listItem", "rawInline"],
      attributes: {
        markdownCheckbox: { default: null, rendered: false, keepOnSplit: false, parseHTML: () => null },
      },
    }];
  },
  addInputRules() {
    return [
      new InputRule({
        find: /^\[([ x])\] $/,
        handler: ({ state, range, match }) => {
          const { tr, schema } = state;
          const $start = tr.doc.resolve(range.from);
          if (
            $start.depth < 3 ||
            $start.parentOffset !== 0 ||
            $start.parent.type !== schema.nodes.paragraph ||
            $start.index(-1) !== 0 ||
            $start.node(-1).type !== schema.nodes.listItem ||
            $start.node(-2).type !== schema.nodes.bulletList
          ) return null;

          // "- " already created a bullet. Lift all its blocks, splitting off sibling bullets.
          const blocks = new NodeRange($start, tr.doc.resolve($start.end(-1)), $start.depth - 1);
          const parentDepth = $start.depth - 3;
          tr.lift(blocks, parentDepth);
          const lifted = new NodeRange(
            tr.doc.resolve(tr.mapping.map(blocks.start)),
            tr.doc.resolve(tr.mapping.map(blocks.end, -1)),
            parentDepth,
          );
          const taskList = schema.nodes[this.options.taskListTypeName];
          tr.wrap(lifted, [
            { type: taskList },
            { type: this.type, attrs: { checked: match[1] === "x" } },
          ]);
          tr.delete(tr.mapping.map(range.from), tr.mapping.map(range.to));

          // A fragment left by this split reopens as tasks only if every item is a checkbox.
          function promote(list: PMNode, pos: number) {
            const tasks = list.children.map(taskFromBullet);
            if (tasks.every(task => task !== null)) tr.replaceWith(pos, pos + list.nodeSize, taskList.create(null, tasks));
          }

          let start = lifted.start;
          const end = start + tr.doc.nodeAt(start)!.nodeSize;
          const index = $start.index(-2);
          if (index + 1 < $start.node(-2).childCount) promote(tr.doc.nodeAt(end)!, end);
          if (tr.doc.nodeAt(end)?.type === taskList && canJoin(tr.doc, end)) tr.join(end);
          if (index > 0) {
            const left = tr.doc.resolve(start).nodeBefore!;
            const pos = start - left.nodeSize;
            promote(left, pos);
            start = pos + tr.doc.nodeAt(pos)!.nodeSize;
          }
          if (tr.doc.resolve(start).nodeBefore?.type === taskList && canJoin(tr.doc, start)) tr.join(start);
        },
      }),
      ...(this.parent?.() ?? []),
    ].map(rule => new InputRule({
      ...rule,
      handler: props => {
        // Markdown tables can only keep inline text, not interactive tasks.
        const { state, range } = props;
        if (findParentNodeClosestToPos(state.doc.resolve(range.from), node => node.type === state.schema.nodes.table)) return null;
        return rule.handler(props);
      },
    }));
  },
});

// TipTap versions before 3.22 don't supply a cell alignment attribute.
const align: Attribute = {
  default: null,
  parseHTML: el => {
    const value = (el.style.textAlign || el.getAttribute("align") || "").trim().toLowerCase();
    return ["left", "center", "right"].includes(value) ? value : null;
  },
  renderHTML: attrs => attrs.align ? { style: `text-align: ${attrs.align}` } : {},
};

// ProseMirror drops row groups, so bound spans while the section is still available.
const rowspan: Attribute = {
  default: 1,
  parseHTML: el => {
    if (!(el instanceof HTMLTableCellElement)) return null;
    if (el.rowSpan === 1) return 1;
    const row = el.closest("tr");
    const group = row?.parentElement;
    if (!row || !(group instanceof HTMLTableSectionElement)) return el.rowSpan;
    const remaining = group.rows.length - row.sectionRowIndex;
    return el.rowSpan === 0 ? remaining : Math.min(el.rowSpan, remaining);
  },
};

const CalloutNode = Node.create({
  name: "callout",
  group: "block",
  content: "block+",
  defining: true,
  addAttributes() {
    return {
      kind: { default: "note" },
      title: { default: null },
      fold: { default: null },
    };
  },
  parseHTML() {
    return [{ tag: "div[data-callout]" }];
  },
  renderHTML({ node, HTMLAttributes }) {
    const kind = String(node.attrs.kind || "note").toLowerCase();
    const label = node.attrs.title || kind.charAt(0).toUpperCase() + kind.slice(1);
    return [
      "div",
      mergeAttributes(HTMLAttributes, {
        "data-callout": kind,
        class: `callout callout-${kind}`,
      }),
      ["div", { class: "callout-title", contenteditable: "false" }, label],
      ["div", { class: "callout-body" }, 0],
    ];
  },
});

function createWikiLinkNode() {
  return Node.create({
    name: "wikiLink",
    group: "inline",
    inline: true,
    atom: true,
    selectable: true,
    addInputRules() {
      return [wikiLinkInputRule];
    },
    dispatchTransaction({ transaction, next }) {
      preventWikiAutolink(transaction);
      next(transaction);
    },
    // Input rules compare their text to ProseMirror's textBetween, one position per atom.
    // Clipboard and getText requests include a range and need the full link instead.
    extendNodeSchema(extension) {
      return extension.name === "wikiLink" ? { leafText: () => "\ufffc" } : {};
    },
    renderText(props) {
      return "range" in props ? wikiSyntax(props.node) : "\ufffc";
    },
    addAttributes() {
      return {
        target: { default: "", parseHTML: el => el.getAttribute("target") },
        heading: { default: null, parseHTML: el => el.getAttribute("heading") },
        blockId: { default: null, parseHTML: el => el.getAttribute("blockId") },
        alias: { default: null, parseHTML: el => el.getAttribute("alias") },
      };
    },
    parseHTML() {
      return [{ tag: "span[data-wiki-link]", getAttrs: el => el.getAttribute("target") === null ? false : null }];
    },
    renderHTML({ node, HTMLAttributes }) {
      const display =
        node.attrs.alias ||
        (node.attrs.heading ? `${node.attrs.target}#${node.attrs.heading}` : node.attrs.target);
      return [
        "span",
        mergeAttributes(HTMLAttributes, {
          "data-wiki-link": node.attrs.target,
          class: "wiki-link",
        }),
        display,
      ];
    },
  });
}

const EmbedNode = Node.create({
  name: "embed",
  group: "block",
  atom: true,
  selectable: true,
  addAttributes() {
    // Don't let TipTap overwrite the visible Markdown with partial HTML attributes.
    const optional = { default: null, parseHTML: () => null };
    return { target: { ...optional, default: "" }, heading: optional, blockId: optional, alias: optional };
  },
  renderText({ node }) {
    return "!" + wikiSyntax(node);
  },
  parseHTML() {
    return [{ tag: "div[data-embed]", getAttrs: el => clipboardEmbed(el.textContent) }];
  },
  renderHTML({ node }) {
    return [
      "div",
      { "data-embed": node.attrs.target, class: "embed-chip" },
      "!" + wikiSyntax(node),
    ];
  },
});

const MathInlineNode = Node.create({
  name: "mathInline",
  group: "inline",
  inline: true,
  content: "text*",
  marks: "",
  code: true,
  parseHTML() {
    return [{ tag: "code[data-math-inline]" }];
  },
  renderHTML() {
    return ["code", { "data-math-inline": "", class: "math-inline" }, 0];
  },
});

// setBlockType strips marks. Read complete runs from the old blocks, but only
// replace labels in blocks that actually converted, within the same undo step.
function keepCodeLinks<T>(tr: Transaction, convert: () => T, afterFence = 0): T {
  const { doc, selection } = tr;
  const firstStep = tr.steps.length;
  const result = convert();
  if (tr.steps.length === firstStep) return result;
  const { schema } = doc.type;
  function expandLinks(block: typeof doc, pos: number) {
    if (!block.isTextblock) return;
    const start = pos + 1;
    if (tr.doc.resolve(tr.mapping.slice(firstStep).map(start)).parent.type !== schema.nodes.codeBlock) return false;
    let end = afterFence;
    block.forEach((child, offset) => {
      const from = start + offset;
      if (from + child.nodeSize <= end || !schema.marks.link.isInSet(child.marks)) return;
      const run = getMarkRange(doc.resolve(from), schema.marks.link);
      if (!run) return;
      end = run.to;
      const begin = Math.max(afterFence, run.from);
      const source = serializeInline(importDoc(block.cut(begin - start, end - start)), {
        prefix: "", eol: "\n", literalCode: true,
      });
      const mapping = tr.mapping.slice(firstStep);
      // Adjacent removed atoms can collapse to one position. Both ends must
      // follow the preceding link when we put its source back.
      tr.replaceWith(mapping.map(begin), mapping.map(end), schema.text(source));
      tr.setMeta("labeledLink", true);
    });
    return false;
  }
  for (const { $from, $to } of selection.ranges) {
    doc.nodesBetween($from.pos, $to.pos, expandLinks);
  }
  return result;
}

// Allow links and inline source through conversions and joins until appendTransaction expands them.
const literalBlockContent = "(text | wikiLink | rawInline | image)*";
const EditorCodeBlock = CodeBlock.extend({
  content: literalBlockContent,
  addCommands() {
    return {
      setCodeBlock: attributes => ({ tr, commands }) =>
        keepCodeLinks(tr, () => commands.setNode(this.name, attributes)),
      toggleCodeBlock: attributes => ({ tr, commands }) =>
        keepCodeLinks(tr, () => commands.toggleNode(this.name, "paragraph", attributes)),
    };
  },
  addInputRules() {
    return this.parent!().map(rule => new InputRule({
      find: rule.find,
      handler: props => keepCodeLinks(props.state.tr, () => rule.handler(props), props.range.to),
    }));
  },
  addAttributes() {
    const { language }: Attributes = this.parent!();
    return {
      language: {
        ...language,
        parseHTML(element: HTMLElement) {
          const info = element.getAttribute("data-slate-code-info");
          return info && !/[\r\n]/.test(info) ? info : language.parseHTML!(element);
        },
      },
    };
  },
  renderHTML({ node, HTMLAttributes }) {
    const info = node.attrs.language;
    const tag = codeTag(info);
    return [
      "pre",
      mergeAttributes(this.options.HTMLAttributes, HTMLAttributes, { "data-slate-code-info": info }),
      ["code", { class: tag ? this.options.languageClassPrefix + tag : null }, 0],
    ];
  },
});

const MathBlockNode = Node.create({
  name: "mathBlock",
  group: "block",
  content: literalBlockContent,
  marks: "",
  code: true,
  defining: true,
  parseHTML() {
    return [{ tag: "pre[data-math-block]" }];
  },
  renderHTML() {
    return ["pre", { "data-math-block": "", class: "math-block" }, ["code", 0]];
  },
});

const FootnoteReferenceNode = Node.create({
  name: "footnoteReference",
  group: "inline",
  inline: true,
  atom: true,
  selectable: true,
  addAttributes() {
    return { label: { default: "" } };
  },
  parseHTML() {
    return [{ tag: "sup[data-footnote-ref]" }];
  },
  renderHTML({ node }) {
    return ["sup", { "data-footnote-ref": node.attrs.label, class: "footnote-ref" }, `[${node.attrs.label}]`];
  },
});

const FootnoteDefinitionNode = Node.create({
  name: "footnoteDefinition",
  group: "block",
  content: "block+",
  addAttributes() {
    return { label: { default: "" } };
  },
  parseHTML() {
    return [{ tag: "div[data-footnote-def]" }];
  },
  renderHTML({ node }) {
    return [
      "div",
      { "data-footnote-def": node.attrs.label, class: "footnote-def" },
      ["span", { class: "footnote-def-label", contenteditable: "false" }, `[^${node.attrs.label}]:`],
      ["div", { class: "footnote-def-body" }, 0],
    ];
  },
});

const DirectiveNode = Node.create({
  name: "directive",
  group: "block",
  content: "block+",
  defining: true,
  addAttributes() {
    return {
      name: { default: "" },
      attrs: { default: {} },
    };
  },
  parseHTML() {
    return [{ tag: "div[data-directive]" }];
  },
  renderHTML({ node }) {
    return ["div", { "data-directive": node.attrs.name, class: "directive-block" }, 0];
  },
});

const ColumnListNode = Node.create({
  name: "columnList",
  group: "block",
  content: "column+",
  isolating: true,
  parseHTML() {
    return [{ tag: "div[data-column-list]" }];
  },
  renderHTML() {
    return ["div", { "data-column-list": "", class: "column-list" }, 0];
  },
});

const ColumnNode = Node.create({
  name: "column",
  content: "block+",
  isolating: true,
  addAttributes() {
    return { width: { default: null } };
  },
  parseHTML() {
    return [{ tag: "div[data-column]" }];
  },
  renderHTML({ node }) {
    const style = node.attrs.width ? `flex: 0 0 ${node.attrs.width}%` : "flex: 1";
    return ["div", { "data-column": "", class: "column-item", style }, 0];
  },
});

const RawBlockNode = Node.create({
  name: "rawBlock",
  group: "block",
  atom: true,
  selectable: true,
  addAttributes() {
    return { source: { default: "" } };
  },
  parseHTML() {
    return [{ tag: "pre[data-raw-block]" }];
  },
  renderHTML({ node }) {
    return ["pre", { "data-raw-block": "", class: "raw-block" }, String(node.attrs.source || "")];
  },
});

const RawInlineNode = Node.create({
  name: "rawInline",
  group: "inline",
  inline: true,
  atom: true,
  selectable: true,
  addAttributes() {
    return { source: { default: "", parseHTML: el => el.textContent } };
  },
  renderText(props) {
    const source = props.node.attrs.source;
    return "range" in props && clipboardEmbed(source) ? source : "";
  },
  parseHTML() {
    // Only embeds take precedence over the generic code mark.
    return [{ tag: "code[data-raw-inline]", priority: 60, getAttrs: el => clipboardEmbed(el.textContent) ? null : false }];
  },
  renderHTML({ node }) {
    return ["code", { "data-raw-inline": "", class: "raw-inline" }, String(node.attrs.source || "")];
  },
});

// The Markdown parser keeps standalone embeds as blocks and inline embeds as raw source.
export function imageEmbedView(
  resolve: (target: string) => string,
  mounted: Set<() => void>,
): NodeViewConstructor {
  return (node) => {
    const { dom: chip } = DOMSerializer.renderSpec(document, node.type.spec.toDOM!(node));
    const source = String(node.attrs.source ?? "");
    if (node.isInline && !(source.startsWith("![[") && source.endsWith("]]"))) return { dom: chip };
    const { target, heading, blockId, alias } = node.isInline ? parseWikiTarget(source.slice(3, -2)) : node.attrs;
    if (heading !== null || blockId !== null || /^\/|[:\\]/.test(target) ||
        !/\.(png|jpe?g|gif|webp|svg)$/i.test(target)) return { dom: chip };

    const dom = document.createElement(node.isInline ? "span" : "div");
    const image = document.createElement("img");
    image.className = "image-embed";
    image.draggable = false;
    image.alt = target;
    const size = alias?.match(/^([1-9]\d*)(?:x([1-9]\d*))?$/);
    if (size) {
      image.width = Number(size[1]);
      if (size[2]) image.style.aspectRatio = `${size[1]} / ${size[2]}`;
    }
    image.onerror = () => { dom.replaceChildren(chip); };
    const refresh = () => {
      const src = resolve(target);
      if (src === image.getAttribute("src")) return;
      image.src = src;
      dom.replaceChildren(image);
    };
    mounted.add(refresh);
    refresh();
    return { dom, destroy: () => { mounted.delete(refresh); } };
  };
}

function createVaultImageExtension(callbacks: EditorCallbacks) {
  return Image.extend({
    addNodeView() {
      return ({ node }) => {
        const img = document.createElement("img");
        img.className = "vault-image";
        const refresh = () => {
          const src = callbacks.resolveImageSrc(String(node.attrs.src || ""));
          if (src !== img.getAttribute("src")) img.src = src;
        };
        callbacks.mountedEmbeds?.add(refresh);
        refresh();
        if (node.attrs.alt) img.alt = String(node.attrs.alt);
        if (node.attrs.title) img.title = String(node.attrs.title);
        return { dom: img, destroy: () => { callbacks.mountedEmbeds?.delete(refresh); } };
      };
    },
  });
}

function createCodeBlockChromeExtension(callbacks: EditorCallbacks) {
  return Extension.create({
    name: "codeBlockChrome",
    addKeyboardShortcuts() {
      return {
        "Mod-l": ({ editor }) => {
          const { $from } = editor.state.selection;
          if ($from.parent.type !== editor.schema.nodes.codeBlock) return false;
          return openLanguagePicker(editor, $from.before());
        },
      };
    },
    addProseMirrorPlugins() {
      const editor = this.editor;
      return [
        codeSyntaxPlugin(),
        new Plugin({
          key: new PluginKey("codeBlockChrome"),
          view(view) {
            let editable = view.editable;
            return {
              update(view, previous) {
                if (previous.doc !== view.state.doc || !view.editable) closeLanguagePicker();
                if (editable === view.editable) return;
                editable = view.editable;
                view.dom.querySelectorAll<HTMLButtonElement>(".code-block-lang").forEach(button => {
                  button.disabled = !editable;
                });
              },
              destroy: closeLanguagePicker,
            };
          },
          appendTransaction(_, previous, state) {
            if (previous.doc === state.doc) return null;
            const { doc, schema } = state;
            const from = previous.doc.content.findDiffStart(doc.content);
            if (from === null) return null;
            const end = previous.doc.content.findDiffEnd(doc.content);
            if (!end || end.b <= from) return null;
            const tr = state.tr;
            doc.nodesBetween(from, end.b, (node, pos, parent) => {
              if (node.type === schema.nodes.image && (parent?.type.spec.code || schema.marks.code.isInSet(node.marks))) {
                const source = serializeInline(asParagraph(importDoc(node.mark([]))), { prefix: "", eol: "\n" });
                const start = tr.mapping.map(pos);
                tr.replaceWith(start, start + node.nodeSize, schema.text(source, node.marks));
                return;
              }
              if (node.type === schema.nodes.rawInline) {
                let source = String(node.attrs.source);
                if (!parent?.type.spec.code) {
                  if (!source.startsWith("![[") || !schema.marks.code.isInSet(node.marks)) return;
                  // The code span serializer adds the table escape back on save.
                  if (findParentNodeClosestToPos(doc.resolve(pos), ancestor => ancestor.type === schema.nodes.table)) {
                    source = source.replace(/\\\|/g, "|");
                  }
                }
                const start = tr.mapping.map(pos);
                tr.replaceWith(start, start + node.nodeSize, schema.text(source, node.marks));
                return;
              }
              if (node.type !== schema.nodes.wikiLink) return;
              // Only unescaped pipes split a table cell. Saved aliases can already contain \|.
              const unsafeTableAlias = /(?:^|[^\\])(?:\\\\)*\|/.test(node.attrs.alias ?? "") &&
                findParentNodeClosestToPos(doc.resolve(pos), ancestor => ancestor.type === schema.nodes.table);
              if (!unsafeTableAlias && !parent?.type.spec.code && !schema.marks.code.isInSet(node.marks)) return;
              const start = tr.mapping.map(pos);
              tr.replaceWith(start, start + node.nodeSize, schema.text(wikiSyntax(node), node.marks));
            });
            return tr.docChanged ? tr.setStoredMarks(state.storedMarks) : null;
          },
          props: {
            nodeViews: {
              codeBlock: (initialNode, view, getPos) => {
                let currentNode = initialNode;
                const wrapper = document.createElement("div");
                wrapper.className = "code-block-wrap";

                const header = document.createElement("div");
                header.className = "code-block-header";
                header.contentEditable = "false";
                header.dataset.codeControls = "";

                const langLabel = document.createElement("button");
                langLabel.type = "button";
                langLabel.className = "code-block-lang";
                langLabel.setAttribute("aria-haspopup", "dialog");
                langLabel.setAttribute("aria-keyshortcuts", "Meta+L");
                langLabel.disabled = !view.editable;
                function updateLabel() {
                  const tag = codeTag(currentNode.attrs.language) || "Plain text";
                  langLabel.textContent = tag;
                  langLabel.title = "Code language: " + tag + " (⌘L)";
                }
                updateLabel();
                langLabel.onclick = () => {
                  const pos = getPos();
                  if (pos !== undefined) openLanguagePicker(editor, pos);
                };

                const copyBtn = document.createElement("button");
                copyBtn.type = "button";
                copyBtn.className = "code-block-copy";
                copyBtn.textContent = "Copy";
                let resetTimer: number | null = null;
                copyBtn.addEventListener("click", (e) => {
                  e.preventDefault();
                  e.stopPropagation();
                  callbacks.onCopyText(currentNode.textContent);
                  copyBtn.textContent = "Copied";
                  copyBtn.classList.add("is-copied");
                  if (resetTimer !== null) window.clearTimeout(resetTimer);
                  resetTimer = window.setTimeout(() => {
                    copyBtn.textContent = "Copy";
                    copyBtn.classList.remove("is-copied");
                    resetTimer = null;
                  }, 1400);
                });

                const pos = getPos();
                if (pos !== undefined && languageBlockAt(view.state.doc, pos)) header.append(langLabel);
                header.append(copyBtn);

                const pre = document.createElement("pre");
                pre.className = "code-block";
                const code = document.createElement("code");
                pre.appendChild(code);

                wrapper.append(header, pre);

                return {
                  dom: wrapper,
                  contentDOM: code,
                  stopEvent: event => event.target instanceof globalThis.Node && header.contains(event.target),
                  ignoreMutation: mutation => header.contains(mutation.target),
                  update(updatedNode) {
                    if (updatedNode.type !== currentNode.type) return false;
                    const changed = currentNode.attrs.language !== updatedNode.attrs.language;
                    currentNode = updatedNode;
                    if (changed) updateLabel();
                    return true;
                  },
                  destroy() {
                    if (resetTimer !== null) window.clearTimeout(resetTimer);
                  },
                };
              },
            },
          },
        }),
      ];
    },
  });
}

export function buildExtensions(callbacks: EditorCallbacks) {
  return [
    // TipTap runs keymaps in reverse order. Let StarterKit undo fence input before exiting code.
    EditorCodeBlock.configure({ HTMLAttributes: { class: "code-block" } }),
    StarterKit.configure({
      link: false,
      underline: false,
      heading: { levels: [1, 2, 3, 4, 5, 6] },
      code: false,
      codeBlock: false,
    }),
    // Markdown allows inline code inside emphasis and links.
    Code.extend({ excludes: "code unlinked", keepOnSplit: false }),
    createCodeBlockChromeExtension(callbacks),
    MarkdownPaste,
    FindHighlightExtension,
    Unlinked,
    LabeledLink.configure({
      openOnClick: false,
      autolink: true,
      HTMLAttributes: { class: "md-link" },
    }),
    Highlight,
    TaskList,
    ChecklistTaskItem.configure({ nested: true }),
    MarkdownTable.configure({ resizable: false }),
    TableRow.extend({
      addAttributes() {
        return { ...this.parent?.(), markdownRow: { default: null, rendered: false, parseHTML: () => null } };
      },
    }),
    TableHeader.extend({ addAttributes() { return { align, ...this.parent?.(), rowspan }; } }),
    TableCell.extend({ addAttributes() { return { align, ...this.parent?.(), rowspan }; } }),
    // Markdown images live inside paragraphs, including in pasted documents.
    createVaultImageExtension(callbacks).configure({ inline: true }),
    CalloutNode,
    createWikiLinkNode(),
    EmbedNode,
    MathInlineNode,
    MathBlockNode,
    FootnoteReferenceNode,
    FootnoteDefinitionNode,
    DirectiveNode,
    ColumnListNode,
    ColumnNode,
    RawBlockNode,
    RawInlineNode,
    Placeholder.configure({
      placeholder: "Start writing, or type / for commands...",
    }),
  ];
}
