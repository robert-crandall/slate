import { expect, test } from "bun:test";
import { Editor, findChildren } from "@tiptap/core";
import { history, undo } from "@tiptap/pm/history";
import { Fragment, Slice } from "@tiptap/pm/model";
import { CellSelection } from "@tiptap/pm/tables";
import { parse, save } from "../vendor/lydie-markdown/src/index";
import { buildExtensions } from "./extensions";
import { changeLink, linkTarget } from "./labeled-link";
import { loadNoteContent } from "./load-note";
import { completeWikiLink, wikiTrigger } from "./wiki-link";

function createEditor(source = "") {
  const original = parse(source);
  const editor = new Editor({
    element: null,
    extensions: buildExtensions({
      onCopyText() {},
      resolveImageSrc: (src) => src,
    }),
    content: original.doc.toJSON(),
  });
  // Unmounted editors don't install input rules or code block normalization.
  for (const plugin of editor.extensionManager.plugins) {
    if (plugin.props.handleTextInput || plugin.props.nodeViews?.codeBlock) editor.registerPlugin(plugin);
  }
  return { editor, original };
}

function paste(editor: Editor, text: string, plain = false, clipboardSlice?: Slice) {
  const event = {
    clipboardData: { files: { length: 0 }, getData: (type: string) => type === "text/plain" ? text : "" },
  } as ClipboardEvent;
  const plugins = editor.extensionManager.plugins;
  let slice = clipboardSlice ?? new Slice(Fragment.from(editor.schema.nodes.paragraph.create(null, editor.schema.text(text))), 1, 1);
  for (const plugin of plugins) {
    if (plugin.props.transformPasted) slice = plugin.props.transformPasted.call(plugin, slice, editor.view, plain);
  }
  return plugins.some(plugin =>
    plugin.props.handlePaste?.call(plugin, editor.view, event, slice),
  );
}

for (const source of [
  "## Head", "- one\n- two", "1. Start", "- [x] Done", "| Name |\n| --- |\n| A |",
  "See ![[image.png|300]] here", "## Guide\n\nSee ![example](image.png) here",
]) {
  test("pasting a complete block behaves like loading " + source, () => {
    const { editor, original } = createEditor();
    expect(paste(editor, source)).toBe(true);
    expect(editor.getJSON()).toEqual(createEditor(source).editor.getJSON());
    const result = save({ original, doc: editor.getJSON() });
    expect(result.verified).toBe(true);
    expect(result.source.trimEnd()).toBe(source);
  });
}

test("typing a space and undoing a word keeps both visible paragraphs", () => {
  const { editor, original } = createEditor("&#32;\n\nA\n\nB");
  editor.registerPlugin(history());
  editor.commands.setTextSelection(editor.state.doc.content.size - 1);
  type(editor, " ");
  const spaced = save({ original, doc: editor.getJSON() });
  expect(spaced.source).toBe(original.source);
  type(editor, "more");
  const saved = save({ original: spaced.parse, doc: editor.getJSON() });
  expect(saved.source).toBe("A\n\nB more");
  expect(editor.commands.undo()).toBe(true);
  expect(save({ original: saved.parse, doc: editor.getJSON() }).source).toBe("A\n\nB");
});

test("reloading renamed links preserves the cursor but drops stale undo and redo", () => {
  const { editor, original } = createEditor("See [[Old]] here");
  editor.registerPlugin(history());
  editor.commands.setTextSelection(8);
  type(editor, "!");
  const saved = save({ original, doc: editor.getJSON() });
  const cursor = editor.state.selection.head;
  const moved = parse(saved.source.replace("Old", "Longer Name"));
  loadNoteContent(editor, moved, true);
  expect(editor.state.selection.head).toBe(cursor);
  expect(editor.commands.undo()).toBe(false);
  expect(editor.commands.redo()).toBe(false);
  expect(save({ original: moved, doc: editor.getJSON() }).source).toBe(moved.source);
});

test("reloaded raw and reference links survive the next rich edit", () => {
  const source = ":::note[label]\nSee [[Old]]\n:::\n\n[See [[Old]]][ref]\n\n[ref]: /dest\n\nBody";
  const { editor } = createEditor(source);
  const moved = parse(source.replaceAll("Old", "New"));
  loadNoteContent(editor, moved, true);
  editor.view.dispatch(editor.state.tr.insertText("!", editor.state.doc.content.size - 1));
  expect(save({ original: moved, doc: editor.getJSON() }).source).toBe(moved.source + "!");
});

test("typing after pasting a standalone embed keeps the image", () => {
  const { editor, original } = createEditor();
  expect(paste(editor, "![[image.png|300]]")).toBe(true);
  expect(editor.state.doc.firstChild?.type.name).toBe("embed");
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe("![[image.png|300]]");
  type(editor, "caption");
  const result = save({ original, doc: editor.getJSON() });
  expect(result.verified).toBe(true);
  expect(result.source.trimEnd()).toBe("![[image.png|300]]\n\ncaption");
});

test.each([
  ["## Heading", "![[old.png]]"], ["## Heading", "next"], ["- one\n- two", "next"],
])("typing after replacing text with %s leaves %s alone", (source, next) => {
  const { editor, original } = createEditor("replace\n\n" + next);
  editor.commands.setTextSelection({ from: 1, to: 8 });
  expect(paste(editor, source)).toBe(true);
  type(editor, "!");
  const result = save({ original, doc: editor.getJSON() });
  expect(result.verified).toBe(true);
  expect(result.source.trimEnd()).toBe(source + "!\n\n" + next);
});

test.each(["- [x] one", "- [x] one\n- [x] two"])("replacing a parent task preserves %s and leaves its child alone", source => {
  const tail = "\n  - [ ] child\n- [ ] after";
  const { editor, original } = createEditor("- [ ] parent" + tail);
  editor.commands.setTextSelection({ from: 3, to: 9 });
  expect(paste(editor, source)).toBe(true);
  type(editor, "!");
  const result = save({ original, doc: editor.getJSON() });
  expect(result.verified).toBe(true);
  expect(result.source.trimEnd()).toBe(source + "!" + tail);
});

test.each([
  ["- before", "- one\n- two", "- before\n- one\n- two"],
  ["1. before", "1. one\n2. two", "1. before\n2. one\n3. two"],
  ["1. before", "![[pic.png|300]]", "1. before\n2. ![[pic.png|300]]"],
  ["- [ ] before", "- [x] one\n- [ ] two", "- [ ] before\n- [x] one\n- [ ] two"],
  ["- before", "## Heading", "- before\n\n## Heading"],
])("pasting into an empty item after %s inserts %s without a blank bullet", (note, source, expected) => {
  const { editor, original } = createEditor(note);
  editor.commands.setTextSelection(editor.state.doc.content.size - 3);
  expect(editor.commands.splitListItem(editor.isActive("taskItem") ? "taskItem" : "listItem")).toBe(true);
  expect(paste(editor, source)).toBe(true);
  const result = save({ original, doc: editor.getJSON() });
  expect(result.verified).toBe(true);
  expect(result.source.trimEnd()).toBe(expected);
});

test.each([
  ["- one\n- two", "- before\n- one\n- two\n- after"],
  ["## Heading", "- before\n\n## Heading\n\n- after"],
])("pasting %s over the entire middle item keeps both siblings", (source, expected) => {
  const { editor, original } = createEditor("- before\n- replace\n- after");
  editor.state.doc.descendants((node, pos) => {
    if (node.text === "replace") editor.commands.setTextSelection({ from: pos, to: pos + node.nodeSize });
  });
  expect(paste(editor, source)).toBe(true);
  expect(editor.getJSON()).toEqual(createEditor(expected).editor.getJSON());
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe(expected);
});

test.each([
  [false, "## Title", "- before\n\n## Title\n\n- parent\n  - child\n- after"],
  [false, "- one\n- two", "- before\n- one\n- two\n- parent\n  - child\n- after"],
  [false, "**one**\n\n**two**", "- before\n\n**one**\n\n**two**\n\n- parent\n  - child\n- after"],
  [true, "- one\n- two", "- before\n- one\n- two\n  - child\n- after"],
  [true, "## Title", "- before\n\n## Title\n\n- child\n\n* after"],
])("block paste at a parent bullet (replace: %s) keeps children and siblings: %s", (replace, source, expected) => {
  const { editor, original } = createEditor("- before\n- parent\n  - child\n- after");
  editor.state.doc.descendants((node, pos) => {
    if (node.text === "parent") editor.commands.setTextSelection({ from: pos, to: replace ? pos + node.nodeSize : pos });
  });
  expect(paste(editor, source)).toBe(true);
  const result = save({ original, doc: editor.getJSON() });
  expect(result.verified).toBe(true);
  expect(editor.getJSON()).toEqual(createEditor(expected).editor.getJSON());
  expect(result.source.trimEnd()).toBe(expected);
});

test.each([
  " **bold** ", " **first**\n\n## Middle\n\n**last**  ",
  "\n**bold**", "**bold**\n", "\n\n**bold**", "**bold**\n\n", "\n\n**bold**\n\n",
])("paste keeps spacing where %s joins text", source => {
  const { editor, original } = createEditor("leftright");
  editor.commands.setTextSelection(5);
  expect(paste(editor, source)).toBe(true);
  const expected = source.replace(/^\n+|\n+$/g, "\n\n");
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe("left" + expected + "right");
});

test("a pasted heading does not swallow a link with an empty label", () => {
  const { editor, original } = createEditor();
  const source = "## Files\n\n[](Report.md)";
  expect(paste(editor, source)).toBe(true);
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe(source);
});

test.each(["See `old` here", "See  here"])("paste respects selected or toggled inline code in %s", source => {
  const { editor, original } = createEditor(source);
  if (source.includes("old")) {
    editor.commands.setTextSelection({ from: 5, to: 8 });
  } else {
    editor.commands.setTextSelection(5);
    editor.commands.toggleCode();
  }
  expect(paste(editor, "**new**")).toBe(true);
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe("See `**new**` here");
});

test("explicit inline code on a blank line keeps Markdown literal", () => {
  const { editor, original } = createEditor();
  editor.commands.toggleCode();
  expect(paste(editor, "# install dependencies")).toBe(true);
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe("`# install dependencies`");
});

test("a multiline paste after inline code keeps its blocks", () => {
  const { editor, original } = createEditor("Run `npm test`");
  editor.commands.setTextSelection(editor.state.doc.content.size - 1);
  expect(paste(editor, "Plan:\n\n- one\n- two")).toBe(true);
  const result = save({ original, doc: editor.getJSON() });
  expect(result.verified).toBe(true);
  expect(result.source.trimEnd()).toBe("Run `npm test`Plan:\n\n- one\n- two");
});

test("Enter after inline code starts a normal paragraph for a pasted heading", () => {
  const { editor, original } = createEditor("Run `npm test`");
  editor.commands.setTextSelection(editor.state.doc.content.size - 1);
  editor.commands.splitBlock();
  expect(paste(editor, "## Next")).toBe(true);
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe("Run `npm test`\n\n## Next");
});

test("pasted checklist with bold code stays editable and saves with one CRLF per line", () => {
  const { editor, original } = createEditor("replace\r\n");
  editor.commands.setTextSelection({ from: 1, to: 8 });
  const source = "- [ ] **`x`**\r\n- [x] done";
  expect(paste(editor, source)).toBe(true);
  editor.state.doc.check();
  expect(editor.getJSON()).toEqual(createEditor(source).editor.getJSON());
  editor.commands.setTextSelection(3);
  expect(editor.commands.updateAttributes("taskItem", { checked: true })).toBe(true);
  const result = save({ original, doc: editor.getJSON() });
  expect(result.verified).toBe(true);
  expect(result.source).toBe("- [x] **`x`**\r\n- [x] done\r\n");
});

test("bold inline code does not discard other pasted blocks or their Markdown", () => {
  const { editor, original } = createEditor();
  const source = "## Heading\n\n**`code`**\n\n- after";
  expect(paste(editor, source)).toBe(true);
  editor.state.doc.check();
  expect(editor.state.doc.firstChild?.type.name).toBe("heading");
  expect(editor.state.doc.lastChild?.type.name).toBe("bulletList");
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe(source);
});

test.each([true, false])("URL paste over a selection respects literal mode: %s", plain => {
  const { editor } = createEditor("label");
  editor.commands.setTextSelection({ from: 1, to: 6 });
  const url = "https://example.com";
  expect(paste(editor, url, plain)).toBe(true);
  expect(editor.state.doc.textContent).toBe(plain ? url : "label");
  const link = editor.state.doc.firstChild?.firstChild?.marks.find(mark => mark.type.name === "link");
  expect(link?.attrs.href).toBe(plain ? undefined : url);
});

test("cell text accepts literal Markdown and inline wiki links", () => {
  const { editor, original } = createEditor("| Header | Next |\n| --- | --- |\n| Row | End |\n");
  editor.state.doc.descendants((node, pos) => {
    if (node.text === "Row") editor.commands.setTextSelection({ from: pos, to: pos + node.nodeSize });
  });
  expect(paste(editor, "**new**", true)).toBe(true);
  expect(paste(editor, " [[Plan|next]]")).toBe(true);
  expect(editor.state.selection.$from.nodeBefore?.type.name).toBe("wikiLink");
  const result = save({ original, doc: editor.getJSON() });
  expect(result.verified).toBe(true);
  expect(result.source).toContain("| \\*\\*new\\*\\* [[Plan\\|next]] | End |");
});

test.each(["$a|b$", "![a|b](p.png)", "[link](a|b)", "![[p.png|300]]"])("cell paste keeps %s in one column", source => {
  const { editor, original } = createEditor("| H | I |\n| --- | --- |\n| Row | End |");
  editor.state.doc.descendants((node, pos) => {
    if (node.text === "Row") editor.commands.setTextSelection({ from: pos, to: pos + node.nodeSize });
  });
  expect(paste(editor, source)).toBe(true);
  const result = save({ original, doc: editor.getJSON() });
  expect(result.verified).toBe(true);
  const row = result.parse.doc.firstChild!.lastChild!;
  expect(row.childCount).toBe(2);
  expect(row.lastChild?.textContent).toBe("End");
  if (source.startsWith("![[")) {
    expect(editor.state.selection.$from.nodeBefore?.type.name).toBe("rawInline");
    expect(result.source).toContain("| ![[p.png\\|300]] | End |");
  } else {
    expect(row.firstChild?.textContent).toBe(source);
  }
});

test.each(["", "Run `npm test`"])("an intro and list paste on an empty line after %s stays editable", note => {
  const { editor, original } = createEditor(note);
  if (note) {
    editor.commands.setTextSelection(editor.state.doc.content.size - 1);
    editor.commands.splitBlock();
  }
  const source = "Plan:\n\n- one\n- two";
  expect(paste(editor, source)).toBe(true);
  type(editor, "!");
  const result = save({ original, doc: editor.getJSON() });
  expect(result.verified).toBe(true);
  expect(result.source.trimEnd()).toBe((note ? note + "\n\n" : "") + source + "!");
});

test.each(["", "right"])("typing after a pasted list stays in its last item before %s", suffix => {
  const { editor, original } = createEditor("left" + suffix);
  editor.commands.setTextSelection(5);
  expect(paste(editor, "- one\n- two")).toBe(true);
  type(editor, "!");
  const result = save({ original, doc: editor.getJSON() });
  expect(result.source.trimEnd()).toBe("left\n\n- one\n- two!" + (suffix ? "\n\nright" : ""));
});

test("pasting a row over inline code preserves both cells and their links", () => {
  const { editor, original } = createEditor("| H | I |\n| --- | --- |\n| `code` | b |");
  editor.state.doc.descendants((node, pos) => {
    if (node.text === "code") editor.commands.setTextSelection({ from: pos, to: pos + 4 });
  });
  const expected = "| H | I |\n| --- | --- |\n| build | [Guide](guide.md) |";
  const row = editor.schema.nodeFromJSON(parse(expected).doc.toJSON()).firstChild!.lastChild!;
  expect(paste(editor, "build\tGuide", false, new Slice(row.content, 0, 0))).toBe(true);
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe(expected);
});

test("pasting across selected cells lets the table repeat the literal text", () => {
  const { editor } = createEditor("| H | I |\n| --- | --- |\n| A | B |");
  const cells: number[] = [];
  editor.state.doc.descendants((node, pos) => {
    if (node.type.name === "tableCell") cells.push(pos);
  });
  editor.view.dispatch(editor.state.tr.setSelection(CellSelection.create(editor.state.doc, cells[0], cells[1])));
  expect(paste(editor, "**text**")).toBe(true);
  expect(editor.state.doc.firstChild?.lastChild?.textContent).toBe("**text****text**");
});

test("pasted Markdown joins adjacent text but undoes separately from typing on both sides", () => {
  const { editor, original } = createEditor("after");
  editor.registerPlugin(history());
  type(editor, "before ");
  expect(paste(editor, "See **this** and [[Note]]")).toBe(true);
  type(editor, "! ");
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe("before See **this** and [[Note]]! after");
  expect(editor.commands.undo()).toBe(true);
  expect(editor.state.selection.$from.nodeBefore?.type.name).toBe("wikiLink");
  expect(editor.commands.undo()).toBe(true);
  expect(editor.state.doc.textContent).toBe("before after");
  expect(editor.commands.redo()).toBe(true);
  expect(editor.state.selection.$from.nodeBefore?.type.name).toBe("wikiLink");
});

test("pasting a YAML-looking fragment at the start keeps it in the body", () => {
  const { editor, original } = createEditor();
  expect(paste(editor, "---\ntitle: pasted\n---\n\n## Body")).toBe(true);
  const result = save({ original, doc: editor.getJSON() });
  expect(parse(result.source).frontmatter).toBeNull();
  expect(result.source).toContain("title: pasted");
  expect(result.source).toContain("## Body");
});

function type(editor: Editor, text: string) {
  for (const char of text) {
    const { from, to } = editor.state.selection;
    const insert = () => editor.state.tr.insertText(char, from, to);
    const handled = editor.state.plugins.some((plugin) =>
      plugin.props.handleTextInput?.call(plugin, editor.view, from, to, char, insert),
    );
    if (!handled) editor.view.dispatch(insert());
  }
}

test.each([
  ["https://example.com", "https://example.com"],
  ["example.com/docs", "https://example.com/docs"],
  ["example.com/Guide.md", "https://example.com/Guide.md"],
  ["https://example.com/a(b)", "https://example.com/a(b)"],
  ["Folder/Other.md", "Folder/Other.md"],
  ["Guide.md", "Guide.md"],
  ["#setup", "#setup"],
])("typing a labeled link to %s saves and reloads it in a task", (input, href) => {
  const { editor, original } = createEditor("*  untouched\n\n- [x] See\n");
  editor.commands.setTextSelection(editor.state.doc.content.size - 3);
  type(editor, " [site](" + input + ")!");
  const result = save({ original, doc: editor.getJSON() });
  expect(result.source).toBe("*  untouched\n\n- [x] See [site](" + href + ")!\n");
  expect(result.verified).toBe(true);
  expect(editor.getJSON()).toEqual(createEditor(result.source).editor.getJSON());
});

test.each([
  ["site", "https://example.org/docs", ""],
  ["visit example.com now", "https://example.org/docs", "#info"],
  ["Email bob@example.com now", "My Notes/Guide.md", ""],
  ["Guide", "Folder/Guide.md", ""],
  ["Mail", "mailto:test@example.org", ""],
])("closing a typed link for %s after pasting %s", (label, url, suffix) => {
  const { editor, original } = createEditor();
  for (const plugin of editor.extensionManager.plugins) {
    if (plugin.spec.appendTransaction && !plugin.props.nodeViews?.codeBlock) editor.registerPlugin(plugin);
  }
  type(editor, `[${label}](`);
  if (!paste(editor, url)) {
    // ProseMirror's default paste dispatch runs TipTap's paste rules.
    editor.view.dispatch(editor.state.tr.replaceSelectionWith(editor.schema.text(url))
      .setMeta("paste", true).setMeta("uiEvent", "paste"));
  }
  type(editor, suffix + ")!");
  const saved = save({ original, doc: editor.getJSON() });
  expect(saved.source.trimEnd()).toBe(`[${label}](${url.replaceAll(" ", "%20")}${suffix})!`);
  expect(createEditor(saved.source).editor.getJSON()).toEqual(editor.getJSON());
});

test("a copied domain with the same HTTPS destination completes a typed link", () => {
  const { editor, original } = createEditor();
  type(editor, "[site](");
  expect(paste(editor, "[example.com](https://example.com)")).toBe(true);
  type(editor, ")");
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe("[site](https://example.com)");
});

test.each(["[", "[site]("])("closing a typed link after %s never replaces a different link", prefix => {
  const { editor } = createEditor();
  type(editor, prefix);
  expect(paste(editor, "[https://example.org](https://other.com)")).toBe(true);
  type(editor, prefix === "[" ? "](example.com)" : ")");
  expect(editor.state.doc.textContent).toStartWith(prefix);
  expect(editor.state.doc.firstChild?.child(1).marks[0].attrs.href).toBe("https://other.com");
});

test("a list inside a table cell keeps labeled syntax literal and refuses the link command", () => {
  const { editor, original } = createEditor("| Header |\n| --- |\n| Row |\n");
  editor.state.doc.descendants((node, pos) => {
    if (node.text === "Row") editor.commands.setTextSelection(pos);
  });
  expect(linkTarget(editor.state)).not.toBeNull();
  type(editor, "- [site](Guide.md) ");
  expect(editor.isActive("bulletList")).toBe(true);
  expect(linkTarget(editor.state)).toBeNull();
  expect(parse(save({ original, doc: editor.getJSON() }).source).doc.textContent).toContain("[site](Guide.md) Row");
});

test("a literal backtick in earlier inline code does not block a later link", () => {
  const { editor, original } = createEditor("See ``a`b`` then");
  editor.commands.setTextSelection(editor.state.doc.content.size - 1);
  type(editor, " [site](example.com)");
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe("See ``a`b`` then [site](https://example.com)");
});

test("undo separates the typed link conversion from typing on both sides", () => {
  const { editor } = createEditor();
  editor.registerPlugin(history());
  type(editor, "See [site](example.com)!");
  editor.commands.undo();
  expect(editor.state.doc.textContent).toBe("See site");
  editor.commands.undo();
  expect(editor.state.doc.textContent).toBe("See [site](example.com)");
});

test.each([
  "\\[escaped](example.com)", "[unsafe](JaVaScRiPt:alert(1))",
  "[unsafe](data:text/html,hello)", "[unsafe](file:///tmp/test)", "[[wiki](example.com)",
  "`see [site](example.com)", "``one ` [site](example.com)", "[ ](example.com)",
])("typing %s leaves the syntax literal", source => {
  const { editor } = createEditor();
  type(editor, source);
  expect(editor.state.doc.textContent).toBe(source);
  expect(editor.state.doc.rangeHasMark(0, editor.state.doc.content.size, editor.schema.marks.link)).toBe(false);
});

test("image syntax still inserts an image instead of a link", () => {
  const { editor, original } = createEditor();
  type(editor, "![image](photo.png)");
  expect(editor.state.doc.firstChild?.firstChild?.type.name).toBe("image");
  expect(save({ original, doc: editor.getJSON() }).source).toBe("![image](photo.png)\n");
});

test("a labeled link stays literal inside inline code", () => {
  const { editor, original } = createEditor();
  type(editor, "`[site](https://example.com)`");
  expect(save({ original, doc: editor.getJSON() }).source).toBe("`[site](https://example.com)`\n");
});

test("Select All can link a single paragraph to a note with spaces", () => {
  const { editor, original } = createEditor("Guide");
  editor.commands.selectAll();
  const target = linkTarget(editor.state)!;
  expect(target.text).toBe("Guide");
  editor.view.dispatch(changeLink(editor.state, target, { text: target.text, url: "My Notes/Guide.md#start" })!);
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe("[Guide](My%20Notes/Guide.md#start)");
});

test("creating, editing and removing a link preserve formatting and undo independently", () => {
  const { editor, original } = createEditor("**site**");
  editor.registerPlugin(history());
  const markdown = () => save({ original, doc: editor.getJSON() }).source.trimEnd();
  editor.commands.setTextSelection({ from: 1, to: 5 });
  function apply(change: { text: string; url: string } | null) {
    const target = linkTarget(editor.state);
    if (!target) throw new Error("Missing link target");
    const tr = changeLink(editor.state, target, change);
    if (!tr) throw new Error("Invalid link edit");
    editor.view.dispatch(tr);
  }
  apply({ text: "site", url: "example.com" });
  const created = "[**site**](https://example.com)";
  expect(markdown()).toBe(created);
  editor.commands.setTextSelection(3);
  apply({ text: "Guide", url: "Guide.md" });
  const edited = "[**Guide**](Guide.md)";
  expect(markdown()).toBe(edited);
  editor.commands.setTextSelection(2);
  apply(null);
  expect(markdown()).toBe("**Guide**");
  type(editor, "!");
  for (const expected of ["**Guide**", edited, created, "**site**"]) {
    expect(editor.commands.undo()).toBe(true);
    expect(markdown()).toBe(expected);
  }
});

function linkEditor(source = "") {
  const { editor, original } = createEditor(source);
  editor.view.updateState(editor.state.reconfigure({ plugins: editor.extensionManager.plugins }));
  const dispatch = editor.extensionManager.dispatchTransaction(tr => editor.view.dispatch(tr));
  return { editor, original, dispatch };
}

test.each([
  ["https://www.example.com/docs?a=1&b=2", "https&#0000058;//www&#0000046;example.com/docs?a=1&b=2"],
  ["http://example.org", "http&#0000058;//example.org"],
  ["www.example.org", "www&#0000046;example.org"],
  ["me+notes@www.example.org", "me+notes&#0000064;www&#0000046;example.org"],
  ["me@école.fr", "me&#0000064;école.fr"],
])("Remove keeps %s plain across saves and one undo restores the destination", (label, markdown) => {
  const neighbor = "\n\nSee https://example.net and a&#64;example.org  \n";
  const { editor, original, dispatch } = linkEditor(`[${label}](Guide.md "Docs")` + neighbor);
  editor.commands.setTextSelection(2);
  dispatch(changeLink(editor.state, linkTarget(editor.state)!, null)!);
  const saved = save({ original, doc: editor.getJSON() });
  expect(saved.source).toBe(markdown + neighbor);
  expect(saved.verified).toBe(true);
  expect(save({ original: saved.parse, doc: editor.getJSON() }).source).toBe(saved.source);
  expect(undo(editor.state, dispatch)).toBe(true);
  expect(save({ original: saved.parse, doc: editor.getJSON() }).source).toBe(original.source);

  loadNoteContent(editor, parse("Another note"));
  editor.commands.selectAll();
  const reopened = parse(saved.source);
  loadNoteContent(editor, reopened);
  const paragraph = editor.state.doc.firstChild!;
  expect(paragraph.textContent).toBe(label);
  expect(paragraph.rangeHasMark(0, paragraph.content.size, editor.schema.marks.link)).toBe(false);
  expect(save({ original: reopened, doc: editor.getJSON() }).source).toBe(saved.source);
});

test("whitespace after a reopened email leaves only the next typed URL linked", () => {
  const email = "a%@example.org";
  const url = "https://example.org";
  const { editor, original, dispatch } = linkEditor(`<${email}>`);
  dispatch(changeLink(editor.state, linkTarget(editor.state)!, null)!);
  const reopened = linkEditor(save({ original, doc: editor.getJSON() }).source);
  reopened.editor.commands.setTextSelection(reopened.editor.state.doc.content.size - 1);
  reopened.dispatch(reopened.editor.state.tr.insertText(" "));
  reopened.dispatch(reopened.editor.state.tr.insertText(url + " "));
  const { doc, schema } = reopened.editor.state;
  expect(doc.rangeHasMark(1, email.length + 1, schema.marks.link)).toBe(false);
  expect(doc.nodeAt(email.length + 2)?.marks[0]?.attrs.href).toBe(url);
});

test("a removed URL stays plain before whitespace but can be linked again or retyped", () => {
  const label = "https://example.com";
  const { editor, original, dispatch } = linkEditor(label);
  dispatch(changeLink(editor.state, linkTarget(editor.state)!, null)!);
  dispatch(editor.state.tr.insertText(" "));
  expect(editor.state.doc.rangeHasMark(1, label.length + 1, editor.schema.marks.link)).toBe(false);
  const saved = save({ original, doc: editor.getJSON() });
  const reopened = linkEditor(saved.source);
  reopened.editor.commands.selectAll();
  const target = linkTarget(reopened.editor.state)!;
  expect(target.link).toBeUndefined();
  expect(target.marks).not.toBeNull();
  reopened.dispatch(changeLink(reopened.editor.state, target, { text: label, url: "Other.md" })!);
  expect(save({ original: reopened.original, doc: reopened.editor.getJSON() }).source.trimEnd())
    .toBe(`[${label}](Other.md)`);
  editor.commands.selectAll();
  dispatch(editor.state.tr.deleteSelection());
  dispatch(editor.state.tr.insertText(label + " "));
  expect(editor.state.doc.firstChild!.firstChild!.marks[0]?.attrs.href).toBe(label);
  expect(save({ original: saved.parse, doc: editor.getJSON() }).source.trimEnd()).toBe(label);
});

test("formatting a removed URL as code keeps a single literal address", () => {
  const { editor, original, dispatch } = linkEditor("<https://www.example.org>");
  dispatch(changeLink(editor.state, linkTarget(editor.state)!, null)!);
  editor.commands.selectAll();
  editor.commands.toggleCode();
  const saved = save({ original, doc: editor.getJSON() });
  expect(saved.source.trimEnd()).toBe("`https://www.example.org`");
  expect(saved.verified).toBe(true);
});

test("deleting the text between two unlinked separators preserves both characters", () => {
  const { editor, original, dispatch } = linkEditor("https://www.example.com");
  dispatch(changeLink(editor.state, linkTarget(editor.state)!, null)!);
  dispatch(editor.state.tr.delete(7, 12));
  const saved = save({ original, doc: editor.getJSON() });
  expect(parse(saved.source).doc.textContent).toBe("https:.example.com");
  expect(saved.verified).toBe(true);
});

test("Remove preserves mixed formatting and leaves nearby automatic links alone", () => {
  const { editor, original, dispatch } = linkEditor("[See **https://www.example.com**](Guide.md) and a&#64;example.org");
  editor.commands.setTextSelection(7);
  dispatch(changeLink(editor.state, linkTarget(editor.state)!, null)!);
  const saved = save({ original, doc: editor.getJSON() });
  const reopened = createEditor(saved.source).editor;
  expect(reopened.state.doc.textContent).toBe("See https://www.example.com and a@example.org");
  reopened.commands.setTextSelection(7);
  expect(reopened.isActive("bold")).toBe(true);
  expect(reopened.isActive("link")).toBe(false);
  expect(reopened.state.doc.lastChild!.lastChild!.marks[0]?.attrs.href).toBe("mailto:a@example.org");
  expect(saved.verified).toBe(true);
});

test.each(["type", "paste"])("ordinary %s of a URL saves it verbatim and reopens linked", method => {
  const url = "https://example.com";
  const { editor, original, dispatch } = linkEditor();
  if (method === "type") type(editor, url);
  else if (!paste(editor, url)) {
    dispatch(editor.state.tr.replaceSelectionWith(editor.schema.text(url))
      .setMeta("paste", true).setMeta("uiEvent", "paste"));
  }
  expect(editor.state.doc.rangeHasMark(1, url.length + 1, editor.schema.marks.link)).toBe(method === "paste");
  const saved = save({ original, doc: editor.getJSON() });
  expect(saved.source).toBe(url + "\n");
  expect(parse(saved.source).doc.firstChild!.firstChild!.marks[0]?.attrs.href).toBe(url);
});

test.each(["spec.pdf", "example.com/Guide.md", "<My Note.md>", "<https://example.com/My Note.md>"])("renaming a link preserves %s", destination => {
  const { editor, original } = createEditor(`[old](${destination})`);
  editor.commands.setTextSelection(2);
  const target = linkTarget(editor.state)!;
  editor.view.dispatch(changeLink(editor.state, target, { text: "new", url: target.link!.attrs.href })!);
  const saved = save({ original, doc: editor.getJSON() });
  expect(saved.source.trimEnd()).toBe(`[new](${destination})`);
  expect(createEditor(saved.source).editor.getJSON()).toEqual(editor.getJSON());
});

test("renaming a link still rejects an unchanged unsafe URL", () => {
  const { editor } = createEditor("[old](javascript:alert(1))");
  const target = linkTarget(editor.state)!;
  expect(changeLink(editor.state, target, { text: "new", url: "javascript:alert(1)" })).toBeNull();
});

test.each(["`code`", "see `code` now"])("editing and removing a link keeps %s intact", label => {
  const { editor, original } = createEditor(`[${label}](Guide.md)`);
  const position = label.indexOf("code") + 1;
  editor.commands.setTextSelection(position);
  const target = linkTarget(editor.state)!;
  expect(target.marks).toBeNull();
  expect(changeLink(editor.state, target, { text: "other", url: "#setup" })).toBeNull();
  editor.view.dispatch(changeLink(editor.state, target, { text: target.text, url: "#setup" })!);
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe(`[${label}](#setup)`);
  editor.commands.setTextSelection(position);
  editor.view.dispatch(changeLink(editor.state, linkTarget(editor.state)!, null)!);
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe(label);
  editor.commands.setTextSelection(position);
  expect(linkTarget(editor.state)).toBeNull();
});

test("editing from inside mixed formatting keeps the full label and title", () => {
  const { editor, original } = createEditor('See [the **guide**](Guide.md "Help") now');
  editor.commands.setTextSelection(10);
  const target = linkTarget(editor.state)!;
  expect(target.text).toBe("the guide");
  expect(changeLink(editor.state, target, { text: "other", url: "#setup" })).toBeNull();
  editor.view.dispatch(changeLink(editor.state, target, { text: target.text, url: "#setup" })!);
  const saved = save({ original, doc: editor.getJSON() });
  expect(saved.source.trimEnd()).toBe('See [the **guide**](#setup "Help") now');
  expect(createEditor(saved.source).editor.getJSON()).toEqual(editor.getJSON());
});

test.each(["one\ntwo", "one\n\ntwo", "one [[Note]] two", "a ![image](photo.png)", "one `code`", "a [b](Guide.md)"])(
  "the link editor refuses to replace non-text or overlapping ranges in %s", source => {
    const { editor } = createEditor(source);
    editor.commands.setTextSelection({ from: 1, to: editor.state.doc.content.size - 1 });
    expect(linkTarget(editor.state)).toBeNull();
  },
);

test("typing unknown links in the middle of a task saves literal wiki syntax and keeps the rest intact", () => {
  const source = "*  untouched\n\n- [x] before after\n";
  const { editor, original } = createEditor(source);
  editor.state.doc.descendants((node, pos) => {
    if (node.text === "before after") editor.commands.setTextSelection(pos + "before ".length);
  });
  const links = "[[My Note]] [[Note|alias]] [[Note#Heading]] [[#Next Steps]]";
  type(editor, links + " ");
  const expected = source.replace("before after", "before " + links + " after");
  expect(editor.getJSON()).toEqual(parse(expected).doc.toJSON());
  const result = save({ original, doc: editor.getJSON() });
  expect(result.verified).toBe(true);
  expect(result.source).toBe(expected);
  expect(parse(result.source).doc.toJSON()).toEqual(editor.getJSON());
});

test("HTML import preserves leading zeros and boolean-looking wiki link attributes", () => {
  const { editor, original } = createEditor();
  const link = editor.schema.nodes.wikiLink;
  const rule = link.spec.parseDOM?.find(rule => rule.tag === "span[data-wiki-link]");
  if (!rule?.getAttrs) throw new Error("Missing wiki link HTML parser");
  const attributes = new Map([["target", "007"], ["data-wiki-link", "007"], ["heading", "01"], ["alias", "false"]]);
  const attrs = rule.getAttrs({ getAttribute: (name: string) => attributes.get(name) ?? null } as HTMLElement);
  if (!attrs) throw new Error("Wiki link HTML was rejected");
  expect(attrs.alias).toBe("false");
  editor.view.dispatch(editor.state.tr.replaceSelectionWith(link.create(attrs)));
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe("[[007#01|false]]");
});

test("undo restores the typed brackets in a bullet, not the preceding text", () => {
  const { editor } = createEditor();
  editor.registerPlugin(history());
  type(editor, "- See [[Not yet created]]");
  expect(editor.isActive("bulletList")).toBe(true);
  expect(editor.state.selection.$from.nodeBefore?.type.name).toBe("wikiLink");
  expect(editor.commands.undo()).toBe(true);
  expect(editor.state.doc.textContent).toBe("See [[Not yet created]]");
});

test("autocomplete replaces only the query, after an atom, and undoes as one edit", () => {
  const { editor, original } = createEditor();
  editor.registerPlugin(history());
  type(editor, "[[First]] [[pla");
  expect(wikiTrigger(editor.state)?.query).toBe("pla");
  const completion = completeWikiLink(editor.state, "Home/Plan");
  if (!completion) throw new Error("No completion for [[pla");
  editor.view.dispatch(completion);
  const result = save({ original, doc: editor.getJSON() });
  expect(result.source.trimEnd()).toBe("[[First]] [[Home/Plan]]");
  expect(parse(result.source).doc.toJSON()).toEqual(editor.getJSON());
  expect(editor.commands.undo()).toBe(true);
  expect(wikiTrigger(editor.state)?.query).toBe("pla");
});

test("autocomplete consumes an existing closing pair without eating following text", () => {
  const { editor, original } = createEditor();
  type(editor, "]] after");
  editor.commands.setTextSelection(1);
  type(editor, "[[pla");
  const completion = completeWikiLink(editor.state, "Plan");
  if (!completion) throw new Error("No completion for [[pla");
  editor.view.dispatch(completion);
  type(editor, "!");
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe("[[Plan]]! after");
});

test("an escaped backtick outside code allows suggestions and link conversion", () => {
  const { editor, original } = createEditor();
  type(editor, "\\` [[No");
  expect(wikiTrigger(editor.state)?.query).toBe("No");
  type(editor, "te]]");
  expect(save({ original, doc: editor.getJSON() }).source).toEndWith("[[Note]]\n");
});

test("only a matching backtick run closes an open code span", () => {
  const { editor } = createEditor();
  type(editor, "``one ` two [[Plan");
  expect(wikiTrigger(editor.state)).toBeNull();
  type(editor, "]]");
  expect(editor.state.doc.textContent).toBe("``one ` two [[Plan]]");
  editor.view.dispatch(editor.state.tr.insertText("`` "));
  type(editor, "[[Next");
  expect(wikiTrigger(editor.state)?.query).toBe("Next");
});

test("the closing backtick still turns a literal link into inline code", () => {
  const { editor, original } = createEditor();
  type(editor, "`see [[Not");
  expect(wikiTrigger(editor.state)).toBeNull();
  type(editor, "e]]`");
  const result = save({ original, doc: editor.getJSON() });
  expect(result.source.trimEnd()).toBe("`see [[Note]]`");
});

test("closing backticks around an existing link lets the next link form outside code", () => {
  const { editor, original } = createEditor("[[Plan]]");
  editor.commands.setTextSelection(1);
  type(editor, "`");
  editor.commands.setTextSelection(editor.state.doc.content.size - 1);
  type(editor, "` [[Next]]");
  const expected = "`[[Plan]]` [[Next]]";
  expect(editor.getJSON()).toEqual(parse(expected).doc.toJSON());
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe(expected);
});

test("applying inline code to a selection preserves the link syntax inside the code span", () => {
  const { editor, original } = createEditor();
  type(editor, "see [[Plan]] now");
  editor.commands.selectAll();
  editor.commands.toggleCode();
  const result = save({ original, doc: editor.getJSON() });
  expect(result.source.trimEnd()).toBe("`see [[Plan]] now`");
  expect(parse(result.source).doc.toJSON()).toEqual(editor.getJSON());
});

test("an even backslash prefix allows completion and an escaped bracket stays in the alias", () => {
  const { editor, original } = createEditor();
  type(editor, String.raw`\\[[Plan`);
  expect(wikiTrigger(editor.state)?.query).toBe("Plan");
  type(editor, String.raw`|a\]b]]`);
  expect(editor.state.selection.$from.nodeBefore?.attrs.alias).toBe(String.raw`a\]b`);
  const result = save({ original, doc: editor.getJSON() });
  expect(parse(result.source).doc.toJSON()).toEqual(editor.getJSON());
});

test("bold delimiters around a typed link format the link, not the surrounding text", () => {
  const { editor, original } = createEditor();
  const source = "See **[[Note]]** now";
  type(editor, source);
  expect(editor.getJSON()).toEqual(parse(source).doc.toJSON());
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe(source);
});

test.each(["Format", "/code", "```ts ", "~~~ "])("%s preserves linked runs as literal code in one undo", trigger => {
  const source = 'See [site](Guide.md), [the **guide**](<Guide.md> "Start") and [[Plan|alias]], [next](<My Notes.md>) here.';
  const { editor, original } = createEditor(source);
  const before = editor.state.doc.firstChild!;
  editor.registerPlugin(history());
  if (trigger === "Format") {
    editor.commands.setTextSelection(6);
    editor.commands.toggleCodeBlock();
  } else if (trigger === "/code") {
    type(editor, trigger);
    editor.chain().deleteRange({ from: 1, to: 6 }).toggleCodeBlock().run();
  } else {
    type(editor, trigger);
  }
  expect(editor.isActive("codeBlock")).toBe(true);
  expect(editor.state.doc.textContent).toBe(source);
  expect(editor.state.doc.firstChild?.firstChild?.marks).toHaveLength(0);
  expect(linkTarget(editor.state)).toBeNull();
  const saved = save({ original, doc: editor.getJSON() });
  expect(saved.verified).toBe(true);
  expect(saved.source).toContain("\n" + source + "\n");
  expect(parse(saved.source).doc.firstChild?.textContent).toBe(source);
  expect(editor.commands.undo()).toBe(true);
  // TipTap undoes the input rule first, leaving the typed fence before the paragraph.
  const prefix = trigger.endsWith(" ") ? trigger : "";
  expect(editor.state.doc.textContent).toBe(prefix + before.textContent);
  expect(editor.state.doc.firstChild?.cut(prefix.length).eq(before)).toBe(true);
});

test.each([
  "[www.example.com](http://www.example.com) [a@example.com](mailto:a@example.com)",
  "[https://example.com](https://example.com)tail",
  "[$x$](A.md)[$y$](B.md)",
])("code conversion preserves adjacent link boundaries: %s", source => {
  const { editor, original } = createEditor(source);
  const before = editor.state.doc;
  editor.registerPlugin(history());
  editor.commands.toggleCodeBlock();
  const saved = save({ original, doc: editor.getJSON() });
  expect(saved.source).toContain(source);
  expect(parse(saved.source).doc.textContent).toBe(source);
  editor.commands.undo();
  expect(editor.state.doc.eq(before)).toBe(true);
});

test("undo separates typing at the end of a converted link from changing the block", () => {
  const source = "See [site](Guide.md) now";
  const { editor } = createEditor(source);
  const before = editor.state.doc;
  editor.registerPlugin(history());
  editor.commands.setTextSelection(9);
  editor.commands.toggleCodeBlock();
  type(editor, "!");
  editor.commands.undo();
  expect(editor.state.doc.textContent).toBe(source);
  editor.commands.undo();
  expect(editor.state.doc.eq(before)).toBe(true);
});

test("code conversion keeps links in every selected cell", () => {
  const { editor, original } = createEditor("| H | J |\n| --- | --- |\n| [a](A.md) | [b](B.md) |");
  const before = editor.state.doc;
  const cells: number[] = [];
  before.descendants((node, pos) => {
    if (node.type.name === "tableCell") cells.push(pos);
  });
  editor.registerPlugin(history());
  editor.view.dispatch(editor.state.tr.setSelection(CellSelection.create(before, cells[0], cells[1])));
  editor.commands.toggleCodeBlock();
  const saved = save({ original, doc: editor.getJSON() });
  expect(saved.verified).toBe(true);
  expect(parse(saved.source).doc.textContent).toBe("HJ[a](A.md)[b](B.md)");
  editor.commands.undo();
  expect(editor.state.doc.eq(before)).toBe(true);
});

test("flattening a mixed list in a cell saves its checkbox as text, not a link", () => {
  const { editor, original } = createEditor("| Header |\n| --- |\n| Row |");
  const list = editor.schema.nodeFromJSON(parse("- [x] [site](Guide.md)\n- plain").doc.firstChild!.toJSON());
  editor.state.doc.descendants((node, pos) => {
    if (node.textContent === "Row" && node.isTextblock) {
      editor.view.dispatch(editor.state.tr.replaceWith(pos, pos + node.nodeSize, list));
    }
  });
  const saved = save({ original, doc: editor.getJSON() });
  expect(saved.verified).toBe(true);
  expect(saved.source).toContain("[site](Guide.md)");
  expect(parse(saved.source).doc.textContent).toContain("[x] site");
});

test("a fence typed directly before a linked label is not part of the label", () => {
  const source = "[one](First.md)[two](Second.md)";
  const { editor, original } = createEditor(source);
  type(editor, "~~~ ");
  expect(editor.state.doc.textContent).toBe(source);
  expect(save({ original, doc: editor.getJSON() }).source).toContain("\n" + source + "\n");
});

test("changing a link from optional to required angle brackets reopens without losing the destination", () => {
  const { editor, original } = createEditor("[site](<Guide.md>)");
  const target = linkTarget(editor.state)!;
  editor.view.dispatch(changeLink(editor.state, target, { text: "site", url: "New).md" })!);
  const saved = save({ original, doc: editor.getJSON() });
  expect(saved.verified).toBe(true);
  expect(saved.source).toBe("[site](<New).md>)");
  expect(createEditor(saved.source).editor.getJSON()).toEqual(editor.getJSON());
});

test.each(["heading", "blockquote", "bulletList"])("%s keeps a clickable link", block => {
  const { editor, original } = createEditor("See [site](Guide.md)");
  if (block === "heading") editor.commands.toggleHeading({ level: 2 });
  else if (block === "blockquote") editor.commands.toggleBlockquote();
  else editor.commands.toggleBulletList();
  const saved = save({ original, doc: editor.getJSON() });
  expect(saved.source).toContain("See [site](Guide.md)");
  expect(parse(saved.source).doc.firstChild?.type.name).toBe(block);
  expect(createEditor(saved.source).editor.getJSON()).toEqual(editor.getJSON());
});

test.each(["bulletList", "orderedList", "taskList"])("%s in a table reopens with its link and undoes in one step", block => {
  const source = '| Header |\n| --- |\n| See [the **site**](<Guide.md> "Start") here |\n';
  const { editor, original } = createEditor(source);
  const before = editor.getJSON();
  editor.registerPlugin(history());
  editor.state.doc.descendants((node, pos) => {
    if (node.text === "See ") editor.commands.setTextSelection(pos);
  });
  if (block === "bulletList") editor.commands.toggleBulletList();
  else if (block === "orderedList") editor.commands.toggleOrderedList();
  else editor.commands.toggleTaskList();
  expect(editor.isActive(block)).toBe(true);
  const saved = save({ original, doc: editor.getJSON() });
  expect(saved.verified).toBe(true);
  const expected = block === "taskList" ? source.replace("See", "\\[ ] See") : source;
  expect(saved.source).toBe(expected);
  const reopened = createEditor(saved.source);
  if (block === "taskList") {
    const row = reopened.editor.state.doc.firstChild!.lastChild!;
    expect(row.textContent).toBe("[ ] See the site here");
    expect(row.rangeHasMark(0, row.content.size, reopened.editor.schema.marks.link)).toBe(true);
  } else expect(reopened.editor.getJSON()).toEqual(before);
  expect(save({ original: reopened.original, doc: reopened.editor.getJSON() }).source).toBe(saved.source);
  expect(editor.commands.undo()).toBe(true);
  expect(editor.getJSON()).toEqual(before);
});

test("a table task list saves each checkbox as separate text", () => {
  const { editor, original } = createEditor("| Done |\n| --- |\n| Row |\n");
  editor.commands.toggleTaskList();
  editor.commands.updateAttributes("taskItem", { checked: true });
  editor.commands.selectTextblockEnd();
  expect(editor.commands.splitListItem("taskItem")).toBe(true);
  type(editor, "Next");
  const saved = save({ original, doc: editor.getJSON() });
  expect(saved.verified).toBe(true);
  expect(saved.source).toBe("| \\[x] Done \\[ ] Next |\n| --- |\n| Row |\n");
  const reopened = createEditor(saved.source);
  expect(reopened.editor.state.doc.firstChild!.firstChild!.textContent).toBe("[x] Done [ ] Next");
  expect(save({ original: reopened.original, doc: reopened.editor.getJSON() }).source).toBe(saved.source);
});

test("a typed table list keeps raw links and clickable destinations when the row changes", () => {
  const source = "| Header |\n| --- |\n| See [site](<Guide.md>) and [](Other.md) [x] here |\n\n[x]: Plan.md\n";
  const { editor, original } = createEditor(source);
  editor.state.doc.descendants((node, pos) => {
    if (node.text === "See ") editor.commands.setTextSelection(pos);
  });
  type(editor, "- Also ");
  expect(editor.isActive("bulletList")).toBe(true);
  const saved = save({ original, doc: editor.getJSON() });
  expect(saved.verified).toBe(true);
  expect(saved.source).toBe(source.replace("See", "Also See"));
  expect(parse(saved.source).doc.textContent).toBe("HeaderAlso See site and   here");
});

test("plain text copy and Code Block keep the full syntax of links around the cursor", () => {
  const { editor, original } = createEditor();
  const source = "See [[One#Heading|alias]] and [[Two#^block]]";
  type(editor, source);
  editor.commands.selectAll();
  const copy = editor.extensionManager.plugins.find(plugin => plugin.props.clipboardTextSerializer);
  if (!copy?.props.clipboardTextSerializer) throw new Error("No clipboard text serializer");
  expect(copy.props.clipboardTextSerializer.call(copy, editor.state.selection.content(), editor.view)).toBe(source);
  editor.commands.setTextSelection(6);
  editor.commands.toggleCodeBlock();
  expect(editor.isActive("codeBlock")).toBe(true);
  expect(editor.state.doc.textContent).toBe(source);
  expect(save({ original, doc: editor.getJSON() }).source).toContain("\n" + source + "\n");
});

for (const fence of ["``` ", "~~~ "]) {
  test("prepending a code fence preserves links as literal text: " + fence, () => {
    const { editor, original } = createEditor();
    const source = "[[Plan]] hi [[Other#Heading|alias]]";
    type(editor, source);
    editor.commands.setTextSelection(1);
    type(editor, fence);
    expect(editor.isActive("codeBlock")).toBe(true);
    expect(editor.state.doc.firstChild?.textContent).toBe(source);
    const result = save({ original, doc: editor.getJSON() });
    expect(result.verified).toBe(true);
    expect(parse(result.source).doc.firstChild?.textContent).toBe(source);
    const backspace = { key: "Backspace" } as KeyboardEvent;
    expect(editor.extensionManager.plugins.some(plugin =>
      plugin.props.handleKeyDown?.call(plugin, editor.view, backspace),
    )).toBe(true);
    expect(editor.isActive("paragraph")).toBe(true);
    expect(editor.state.doc.firstChild?.firstChild?.text).toBe(fence);
    expect(editor.state.doc.firstChild?.child(1).type.name).toBe("wikiLink");
  });
}

for (const fence of ["```", "$$"]) {
  test("joining a paragraph into a literal block keeps the typed link: " + fence, () => {
    const { editor, original } = createEditor(fence + "\nstart\n" + fence + "\n\nend\n");
    const start = editor.state.doc.firstChild!.nodeSize + 1;
    editor.commands.setTextSelection(start);
    type(editor, "[[Plan]] ");
    editor.commands.setTextSelection(start);
    expect(editor.commands.joinBackward()).toBe(true);
    const result = save({ original, doc: editor.getJSON() });
    expect(parse(result.source).doc.firstChild?.textContent).toBe("start[[Plan]] end");
  });
}

test.each(["Before ![[photo.png|300]] after", 'Before ![alt](photo.png "Title") after'])("converting to code keeps %s", source => {
  const { editor, original } = createEditor(source);
  editor.commands.toggleCodeBlock();
  const result = save({ original, doc: editor.getJSON() });
  expect(parse(result.source).doc.firstChild?.textContent).toBe(source);
});

test.each(["Before ![[a.png|300]] after", 'Before ![alt](photo.png "Title") after'])("inline code keeps %s literal", source => {
  const { editor, original } = createEditor(source);
  editor.commands.selectAll();
  editor.commands.toggleCode();
  expect(editor.state.doc.textContent).toBe(source);
  expect(save({ original, doc: editor.getJSON() }).source.trimEnd()).toBe("`" + source + "`");
});

for (const row of ["header", "body"]) {
  test("inline code escapes the sized embed once in a table " + row, () => {
    const image = "![[photo.png\\|300]]";
    const source = `| ${row === "header" ? image : "Left"} | Right |\n| --- | --- |\n| ${row === "body" ? image : "ok"} | hi |\n`;
    const { editor, original } = createEditor(source);
    editor.state.doc.descendants((node, pos) => {
      if (node.type.name === "rawInline") editor.commands.setTextSelection({ from: pos, to: pos + 1 });
    });
    editor.commands.toggleCode();
    const result = save({ original, doc: editor.getJSON() });
    expect(result.verified).toBe(true);
    expect(result.source).toBe(source.replace(image, "`" + image + "`"));
    expect(result.parse.doc.firstChild?.child(row === "header" ? 0 : 1).childCount).toBe(2);
  });
}

test.each(["![[photo.png\\|300]]", "![](My%20photo.png)"])("prepending a list marker in a table preserves %s", image => {
  const source = `| Header |\n| --- |\n| See ${image} here |\n`;
  const { editor, original } = createEditor(source);
  editor.state.doc.descendants((node, pos) => {
    if (node.text === "See ") editor.commands.setTextSelection(pos);
  });
  type(editor, "- ");
  const result = save({ original, doc: editor.getJSON() });
  expect(result.source).toContain(`See ${image} here`);
  expect(result.verified).toBe(true);
});

test("prepending a list marker to a table cell keeps previously typed link text", () => {
  const { editor, original } = createEditor("| Header |\n| --- |\n| Row |\n");
  editor.state.doc.descendants((node, pos) => {
    if (node.text === "Row") editor.commands.setTextSelection(pos);
  });
  const start = editor.state.selection.from;
  type(editor, "[[Plan#^id|alias]] ");
  expect(editor.state.doc.nodeAt(start)?.type.name).toBe("wikiLink");
  editor.commands.setTextSelection(start);
  type(editor, "- ");
  expect(editor.isActive("bulletList")).toBe(true);
  const result = save({ original, doc: editor.getJSON() });
  expect(result.verified).toBe(true);
  expect(parse(result.source).doc.textContent).toBe("Header[[Plan#^id|alias]] Row");
});

test("a list in a table keeps literal link text and does not offer completion", () => {
  const { editor, original } = createEditor("| Header |\n| --- |\n| Row |\n");
  editor.state.doc.descendants((node, pos) => {
    if (node.text === "Row") editor.commands.setTextSelection(pos);
  });
  type(editor, "- [[No");
  expect(editor.isActive("bulletList")).toBe(true);
  expect(completeWikiLink(editor.state, "Note")).toBeNull();
  type(editor, "te]] ");
  expect(editor.state.doc.textContent).toContain("[[Note]] Row");
  const result = save({ original, doc: editor.getJSON() });
  expect(parse(result.source).doc.textContent).toContain("[[Note]] Row");
});

test("editing another paragraph preserves a saved table link with an escaped alias pipe", () => {
  const source = "| [[Note\\|a\\|b]] | X |\n| --- | --- |\n| Row | Y |\n\nEnd\n";
  const original = parse(source);
  const { editor } = createEditor();
  loadNoteContent(editor, original);
  editor.commands.setTextSelection(editor.state.doc.content.size - 1);
  type(editor, "!");
  const cell = editor.state.doc.firstChild!.firstChild!.firstChild!;
  expect(cell.firstChild!.firstChild!.type.name).toBe("wikiLink");
  expect(save({ original, doc: editor.getJSON() }).source).toBe(source.replace("End", "End!"));
});

test("moving a multi-pipe link into a table header keeps both columns and the literal link", () => {
  const { editor, original } = createEditor("| Header | Next |\n| --- | --- |\n| Row | End |\n\n[[Note|a|b]]\n");
  const { doc, tr } = editor.state;
  const link = doc.lastChild!.firstChild!;
  tr.delete(doc.firstChild!.nodeSize, doc.content.size);
  doc.descendants((node, pos) => {
    if (node.text === "Header") tr.replaceWith(pos, pos + node.nodeSize, link);
  });
  editor.view.dispatch(tr);
  const result = save({ original, doc: editor.getJSON() });
  expect(result.verified).toBe(true);
  const table = parse(result.source).doc.firstChild!;
  expect(table.type.name).toBe("table");
  expect(table.firstChild!.childCount).toBe(2);
  expect(table.firstChild!.firstChild!.textContent).toBe("[[Note|a|b]]");
  expect(table.firstChild!.lastChild!.textContent).toBe("Next");
});

test("table cells convert a single alias but keep an extra pipe literal in the same cell", () => {
  const { editor, original } = createEditor("| Header | Next |\n| --- | --- |\n| Row | End |\n");
  editor.state.doc.descendants((node, pos) => {
    if (node.text === "Row") editor.commands.setTextSelection(pos);
  });
  type(editor, "[[Note|alias]] [[Note|a|b]] ");
  const result = save({ original, doc: editor.getJSON() });
  expect(result.verified).toBe(true);
  expect(result.source).toContain("[[Note\\|alias]]");
  const row = parse(result.source).doc.firstChild!.lastChild!;
  expect(row.childCount).toBe(2);
  expect(row.firstChild!.textContent).toContain("[[Note|a|b]] Row");
  expect(row.lastChild!.textContent).toBe("End");
});

for (const prefix of ["!", "\\", "code", "codeBlock", "``` ", "~~~ "]) {
  test("no suggestions or conversion in " + prefix, () => {
    const { editor } = createEditor();
    if (prefix === "code") editor.commands.toggleCode();
    else if (prefix === "codeBlock") editor.commands.toggleCodeBlock();
    else type(editor, prefix);
    type(editor, "[[Note");
    expect(wikiTrigger(editor.state)).toBeNull();
    type(editor, "]]");
    expect(editor.state.doc.textContent).toEndWith("[[Note]]");
  });
}

test.each([
  ["1. [x]", "orderedList", "[x]hello"],
  ["3) [ ]", "orderedList", "[ ]hello"],
  ["- [ ]\n- plain\n- [x] done", "bulletList", "[ ]hello"],
])("marker-only text stays editable in a non-task list: %s", (source, kind, edited) => {
  const { editor, original } = createEditor(source);
  expect(save({ original, doc: editor.getJSON() }).source).toBe(source);
  editor.commands.selectTextblockEnd();
  type(editor, "hello");
  const result = save({ original, doc: editor.getJSON() });
  expect(result.verified).toBe(true);
  const list = parse(result.source).doc.firstChild!;
  expect(list.type.name).toBe(kind);
  expect(list.firstChild!.textContent).toBe(edited);
});

test("Space completes an existing bare [ ] in a mixed list", () => {
  const { editor, original } = createEditor("- [ ]\n- plain");
  editor.commands.selectTextblockEnd();
  type(editor, " ");
  expect(editor.isActive("taskItem", { checked: false })).toBe(true);
  const saved = save({ original, doc: editor.getJSON() });
  expect(saved.verified).toBe(true);
  expect(createEditor(saved.source).editor.getJSON()).toEqual(editor.getJSON());
});

test.each(["[]", "[ ]", "[x]"])("typing %s and saving before adding text keeps the checkbox", marker => {
  const { editor, original } = createEditor();
  type(editor, marker + " ");
  const checked = marker === "[x]";
  expect(editor.isActive("taskItem", { checked })).toBe(true);
  const result = save({ original, doc: editor.getJSON() });
  expect(result.source).toBe(checked ? "- [x] \n" : "- [ ] \n");
  expect(result.verified).toBe(true);
  const reopened = createEditor(result.source);
  expect(reopened.editor.getJSON()).toEqual(editor.getJSON());
  expect(save({ original: reopened.original, doc: reopened.editor.getJSON() }).source).toBe(result.source);
});

for (const marker of ["- [ ]", "- [x]", "[]", "[ ]"]) {
  test(`typing ${marker} and a space creates a task that saves and reloads`, () => {
    const { editor, original } = createEditor();
    type(editor, marker + " ");
    const checked = marker === "- [x]";
    expect(editor.isActive("taskItem", { checked })).toBe(true);
    type(editor, "Buy milk");

    const result = save({ original, doc: editor.getJSON() });
    expect(result.verified).toBe(true);
    expect(result.source.trimEnd()).toBe(checked ? "- [x] Buy milk" : "- [ ] Buy milk");
    expect(parse(result.source).doc.toJSON()).toEqual(editor.getJSON());
  });
}

function typeAtBullet(editor: Editor, label: string, text: string) {
  editor.state.doc.descendants((node, pos) => {
    if (node.text === label) editor.commands.setTextSelection(pos);
  });
  type(editor, text);
}

function expectListSave(editor: Editor, original: ReturnType<typeof parse>, expected: string) {
  const saved = save({ original, doc: editor.getJSON() });
  expect(saved.verified).toBe(true);
  expect(saved.source).toBe(expected);
  const reopened = createEditor(saved.source);
  expect(editor.getJSON()).toEqual(reopened.editor.getJSON());
  const second = save({ original: reopened.original, doc: editor.getJSON() });
  expect(second.verified).toBe(true);
  expect(second.source).toBe(expected);
}

test.each([
  ["+ before\n+ todo\n+ after", "+ before\n- [ ] todo\n+ after"],
  ["  + before\n  + todo\n  + after\n", "  + before\n  - [ ] todo\n  + after\n"],
  ["* before\n* todo\n* after", "* before\n- [ ] todo\n* after"],
  ["- before\n- todo\n- after", "- before\n* [ ] todo\n- after"],
  ["+  __same__  \r\n+ todo\r\n  *  _child_\r\n+ **same**\r\n  -  child  \r\n",
   "+  __same__  \r\n- [ ] todo\r\n  *  _child_\r\n+ **same**\r\n  -  child  \r\n"],
  ["*  __same__\n* todo\n* **same**  ", "*  __same__\n- [ ] todo\n* **same**  "],
  ["- [x] done\n- todo", "- [x] done\n- [ ] todo"],
  ["-\n  [x] done\n- todo", "-\n  [x] done\n- [ ] todo"],
  ["- [x]\tdone\n- todo", "- [x]\tdone\n- [ ] todo"],
  ["- [\t] parent\n  - [x] child\n- todo", "- [\t] parent\n  - [x] child\n- [ ] todo"],
  ["*  [x]   _done_  \n* todo", "*  [x]   _done_  \n* [ ] todo"],
  ["+ todo\n+ [X] __done__\n  *  child", "+ [ ] todo\n+ [X] __done__\n  *  child"],
  ["- \\[x] done\n- todo\n- \\[ ] literal", "- \\[x] done\n* [ ] todo\n- \\[ ] literal"],
  ["- [x]\n- todo\n\n[x]: /guide", "- [x]\n* [ ] todo\n\n[x]: /guide"],
  ["- [x] __done__\n- plain\n- todo\n- [ ] later", "- [x] __done__\n- plain\n* [ ] todo\n* [ ] later"],
  ["- [X] __done__\n- [ ] next\n- todo\n-  _plain_", "- [X] __done__\n- [ ] next\n- [ ] todo\n*  _plain_"],
  ["* [x] __prior__\n- todo\n-  _next_", "* [x] __prior__\n* [ ] todo\n-  _next_"],
  ["-  _prior_\n- todo\n* [x] __next__", "-  _prior_\n* [ ] todo\n* [x] __next__"],
  ["+ [x] _prior_\n* todo\n- [X] __next__\n- [ ] last", "- [x] _prior_\n- [ ] todo\n- [X] __next__\n- [ ] last"],
  ["* [X] prior\n- [x] done\n- todo\n- plain", "* [X] prior\n+ [x] done\n+ [ ] todo\n- plain"],
  ["- parent\n  + before\n  + todo\n  + after", "- parent\n  + before\n  - [ ] todo\n  + after"],
  ["- [x] parent\n  +  __before__\n  + todo\n  +  __after__\n- plain",
   "- [x] parent\n  +  __before__\n  - [ ] todo\n  +  __after__\n- plain"],
])("splitting bullets preserves source and reopens as edited: %s", (source, expected) => {
  const { editor, original } = createEditor(source);
  typeAtBullet(editor, "todo", "[ ] ");
  expect(editor.isActive("taskItem", { checked: false })).toBe(true);
  expect(editor.state.selection.$from.parentOffset).toBe(0);
  expect(editor.state.selection.$from.parent.textContent).toBe("todo");
  expectListSave(editor, original, expected);
});

test.each([["- [X] ", "bulletList"], ["[X] ", "paragraph"]])("typing '%s' saves a checked task and undoes to the original marker", (input, block) => {
  const { editor, original } = createEditor();
  editor.registerPlugin(history());
  type(editor, input);
  expect(editor.isActive("taskItem", { checked: true })).toBe(true);
  expectListSave(editor, original, "- [x] \n");
  expect(editor.commands.undo()).toBe(true);
  expect(editor.state.doc.firstChild!.type.name).toBe(block);
  expect(editor.state.doc.textContent).toBe("[X] ");
});

test("typing [X] preserves an existing uppercase task", () => {
  const { editor, original } = createEditor("- [X] __done__\n- todo");
  typeAtBullet(editor, "todo", "[X] ");
  expectListSave(editor, original, "- [X] __done__\n- [x] todo");
});

test("a promoted parent with a tab checkbox saves a subsequent toggle", () => {
  const { editor, original } = createEditor("- [\t] parent\n  - [x] child\n- todo");
  typeAtBullet(editor, "todo", "[ ] ");
  const saved = save({ original, doc: editor.getJSON() });
  expect(saved.verified).toBe(true);
  expect(saved.source).toBe("- [\t] parent\n  - [x] child\n- [ ] todo");

  editor.commands.setTextSelection(3);
  expect(editor.commands.updateAttributes("taskItem", { checked: true })).toBe(true);
  expectListSave(editor, saved.parse, "- [x] parent\n  - [x] child\n- [ ] todo");
});

test.each([
  ["\\[x]", ""],
  ["[x]", "\n\n[x]: /guide"],
])("deleting a mixed checkbox preserves its label: [x] %s", (label, definitions) => {
  const { editor, original } = createEditor("- [x] " + label + "\n- todo" + definitions);
  editor.view.dispatch(editor.state.tr.delete(3, 4));
  const autosave = save({ original, doc: editor.getJSON() });
  expect(autosave.verified).toBe(true);
  expect(autosave.source).toBe("- " + label + "\n- todo" + definitions);
  typeAtBullet(editor, "todo", "[ ] ");
  expectListSave(editor, autosave.parse, "- " + label + "\n* [ ] todo" + definitions);
});

test("a marked checkbox stays in its bullet when a sibling converts", () => {
  const { editor } = createEditor("- [x] done\n- todo");
  editor.commands.setTextSelection({ from: 3, to: 4 });
  editor.commands.setBold();
  const marked = editor.state.doc.firstChild!.firstChild!;
  typeAtBullet(editor, "todo", "[ ] ");
  expect(editor.isActive("taskItem")).toBe(true);
  expect(editor.state.doc.firstChild!.firstChild!.eq(marked)).toBe(true);
});

test("editing a mixed checkbox label keeps one marker and the original children", () => {
  const { editor, original } = createEditor("- [X] parent\n  +  __child__\n- plain");
  editor.commands.selectTextblockEnd();
  type(editor, "!");
  expectListSave(editor, original, "- [X] parent!\n  +  __child__\n- plain");
});

test("typing a task and label in an empty bullet preserves the surrounding lines", () => {
  const { editor, original } = createEditor("+ before\n+\n+  __after__");
  editor.state.doc.descendants((node, pos) => {
    if (node.isTextblock && !node.content.size) editor.commands.setTextSelection(pos + 1);
  });
  type(editor, "[ ] a");
  expectListSave(editor, original, "+ before\n- [ ] a\n+  __after__");
});

test.each([
  ["+ before\n+  __after__", "+ before\n- [ ] a\n+  __after__"],
  ["  + lead\n+ before\n+  __after__", "  + lead\n+ before\n- [ ] a\n+  __after__"],
  ["> One\n>\n> Two\n>\n>   + before\n>   +  __after__", "> One\n>\n> Two\n>\n>   + before\n>   - [ ] a\n>   +  __after__"],
  ["> + before\n> +  __after__\n> \n>  \n> # End", "> + before\n> - [ ] a\n> +  __after__\n> \n>  \n> # End"],
  ["+ before\r\n\n+  __after__\n", "+ before\r\n- [ ] a\r\n\n+  __after__\n"],
  ["Intro\n\n+  before\n\nEnd", "Intro\n\n+  before\n- [ ] a\n\nEnd"],
  ["- parent\n  + before\n  +  __after__", "- parent\n  + before\n  - [ ] a\n  +  __after__"],
  ["  + before\r\n\r\n  +  __after__  \r\n", "  + before\r\n  - [ ] a\r\n\r\n  +  __after__  \r\n"],
  ["+ before\n+  before", "+ before\n- [ ] a\n+  before"],
  ["+ before\n+  [X] __done__", "+ before\n- [ ] a\n-  [X] __done__"],
  ["+ before\n*  [X] __done__", "+ before\n* [ ] a\n*  [X] __done__"],
])("inserting a task before autosave preserves the original bullets: %s", (source, expected) => {
  const { editor, original } = createEditor(source);
  const before = findChildren(editor.state.doc, node => node.text === "before")[0]!;
  editor.commands.setTextSelection(before.pos + before.node.nodeSize);
  expect(editor.commands.splitListItem("listItem")).toBe(true);
  type(editor, "[ ] a");
  expectListSave(editor, original, expected);
});

test.each([
  ["Intro\r\n\r\n  +  __after__\r\n", "Intro\r\n\r\n  - [ ] a\r\n  +  __after__\r\n"],
  [">+  __after__", ">- [ ] a\n>+  __after__"],
  ["> One\n>\n> Two\n>\n>   +  __after__", "> One\n>\n> Two\n>\n>   - [ ] a\n>   +  __after__"],
  ["- parent\n\n  Two\n\n    +  __after__", "- parent\n\n  Two\n\n    - [ ] a\n    +  __after__"],
])("inserting a task before the first bullet keeps its prefix and outer gaps: %s", (source, expected) => {
  const { editor, original } = createEditor(source);
  const start = findChildren(editor.state.doc, node => node.text === "after")[0]!.pos;
  editor.commands.setTextSelection(start);
  expect(editor.commands.splitListItem("listItem")).toBe(true);
  editor.commands.setTextSelection(start);
  type(editor, "[ ] a");
  expectListSave(editor, original, expected);
});

test("inserting two tasks before autosave keeps both in one tight list", () => {
  const { editor, original } = createEditor("- before\n-  __after__");
  editor.commands.selectTextblockEnd();
  expect(editor.commands.splitListItem("listItem")).toBe(true);
  type(editor, "[ ] a");
  expect(editor.commands.splitListItem("taskItem")).toBe(true);
  type(editor, "b");
  expectListSave(editor, original, "- before\n* [ ] a\n* [ ] b\n-  __after__");
});

test("inserting a task and converting its neighbor before autosave preserves both sides", () => {
  const { editor, original } = createEditor("+ before\n+  todo\n+  __after__");
  editor.commands.selectTextblockEnd();
  expect(editor.commands.splitListItem("listItem")).toBe(true);
  type(editor, "[ ] a");
  typeAtBullet(editor, "todo", "[x] ");
  expectListSave(editor, original, "+ before\n- [ ] a\n-  [x] todo\n+  __after__");
});

test("growing a loose checklist beside bullets keeps its blank lines", () => {
  const { editor, original } = createEditor("+ before\n* [ ] one\n\n* [ ] two");
  const two = findChildren(editor.state.doc, node => node.text === "two")[0]!;
  editor.commands.setTextSelection(two.pos + two.node.nodeSize);
  expect(editor.commands.splitListItem("taskItem")).toBe(true);
  type(editor, "three");
  expectListSave(editor, original, "+ before\n* [ ] one\n\n* [ ] two\n\n* [ ] three");
});

test("a bare checkbox left after a split stays literal without rewriting the preceding bullet", () => {
  const { editor, original } = createEditor("*  __two__\n* [ ] \n");
  editor.commands.selectTextblockEnd();
  expect(editor.commands.splitListItem("listItem")).toBe(true);
  type(editor, "[ ] a");
  expectListSave(editor, original, "*  __two__\n\n- [ ] a\n\n* \\[ ]\n");
});

test.each([
  ["+ before\n+  [ ] a", "+ before\n\n- [ ] a\n- [ ] a"],
  ["+ before\n+  a", "+ before\n\n- [ ] a\n\n* a"],
])("inserting a task identical to a possible conversion does not guess its spelling: %s", (source, expected) => {
  const { editor, original } = createEditor(source);
  editor.commands.selectTextblockEnd();
  expect(editor.commands.splitListItem("listItem")).toBe(true);
  type(editor, "[ ] a");
  expectListSave(editor, original, expected);
});

test("splitting bullets promotes both checkbox fragments in the same undo step", () => {
  const { editor } = createEditor("- [x] done\n  - child\n- todo\n- [ ] later");
  editor.registerPlugin(history());
  typeAtBullet(editor, "todo", "[x]");
  const literal = editor.state.tr.insertText(" ").doc;
  type(editor, " ");
  expect(editor.getJSON()).toEqual(createEditor("- [x] done\n  - child\n- [x] todo\n- [ ] later").editor.getJSON());
  expect(editor.commands.undo()).toBe(true);
  expect(editor.state.doc.eq(literal)).toBe(true);
});

test.each([["first", "second"], ["second", "first"]])("converting %s then %s saves one tight checklist", (a, b) => {
  const { editor, original } = createEditor("- first\n- second\n");
  typeAtBullet(editor, a, "[ ] ");
  typeAtBullet(editor, b, "[x] ");
  expect(editor.state.doc.childCount).toBe(1);
  expect(editor.state.selection.$from.parent.textContent).toBe(b);
  const saved = save({ original, doc: editor.getJSON() });
  expect(saved.source).toBe(a === "first" ? "- [ ] first\n- [x] second\n" : "- [x] first\n- [ ] second\n");
  expect(saved.verified).toBe(true);
  const reopened = createEditor(saved.source);
  expect(reopened.editor.getJSON()).toEqual(editor.getJSON());
  expect(save({ original: reopened.original, doc: reopened.editor.getJSON() }).source).toBe(saved.source);
});

test("Tab can indent the newly converted second task under the first", () => {
  const { editor } = createEditor("- first\n- second");
  typeAtBullet(editor, "first", "[ ] ");
  typeAtBullet(editor, "second", "[x] ");
  expect(editor.commands.sinkListItem("taskItem")).toBe(true);
  expect(editor.getJSON()).toEqual(createEditor("- [ ] first\n  - [x] second").editor.getJSON());
});

test("converting the gap joins both checklists with children and undoes in one step", () => {
  const { editor } = createEditor("- first\n- middle\n  - child\n- last\n");
  typeAtBullet(editor, "first", "[x] ");
  typeAtBullet(editor, "last", "[x] ");
  editor.registerPlugin(history());
  typeAtBullet(editor, "middle", "[ ]");
  const withLiteralMarker = editor.state.tr.insertText(" ").doc;
  type(editor, " ");
  expect(editor.getJSON()).toEqual(createEditor("- [x] first\n- [ ] middle\n  - child\n- [x] last\n").editor.getJSON());
  expect(editor.commands.undo()).toBe(true);
  expect(editor.state.doc.eq(withLiteralMarker)).toBe(true);
});

test("conversion stops at preexisting list boundaries, plain bullets and paragraphs", () => {
  const prefix = "- [ ] old\n\n* [x] near";
  const suffix = "\n\n- plain\n\n* [ ] other\n\nBreak\n\n- [ ] after";
  const { editor } = createEditor(prefix + "\n\n- target" + suffix);
  typeAtBullet(editor, "target", "[ ] ");
  expect(editor.getJSON()).toEqual(createEditor(prefix + "\n* [ ] target" + suffix).editor.getJSON());
});

test("converting a middle bullet keeps siblings, child blocks and the cursor before existing text", () => {
  const { editor, original } = createEditor("- before\n- middle\n  +  __child__\n- after\n");
  editor.state.doc.descendants((node, pos) => {
    if (node.text === "middle") editor.commands.setTextSelection(pos);
  });
  type(editor, "[x] new ");
  const result = save({ original, doc: editor.getJSON() });
  expect(result.verified).toBe(true);
  expect(result.source).toBe("- before\n* [x] new middle\n  +  __child__\n- after\n");
  expect(createEditor(result.source).editor.getJSON()).toEqual(editor.getJSON());
});

test("undoing the shortcut restores the literal marker in the bullet", () => {
  const { editor } = createEditor();
  type(editor, "- [ ] ");
  expect(editor.commands.undoInputRule()).toBe(true);
  expect(editor.isActive("bulletList")).toBe(true);
  expect(editor.state.doc.textContent).toBe("[ ] ");
});

test("ordinary bullets and markers after text stay literal", () => {
  const { editor } = createEditor();
  type(editor, "- example [x] ");
  expect(editor.isActive("bulletList")).toBe(true);
  expect(editor.state.doc.textContent).toBe("example [x] ");
});

test("a checkbox marker does not convert a numbered item", () => {
  const { editor } = createEditor();
  type(editor, "1. [x] example");
  expect(editor.isActive("orderedList")).toBe(true);
  expect(editor.state.doc.textContent).toBe("[x] example");
});

for (const label of ["Header", "Row"]) {
  test.each(["[x] ", "[X] ", "[ ] ", "[] "])("typing '%s' in table " + label + " stays text and undoes normally", marker => {
    const source = "| Header |\n| --- |\n| Row |\n";
    const { editor, original } = createEditor(source);
    const before = editor.state.doc;
    editor.registerPlugin(history());
    before.descendants((node, pos) => {
      if (node.text === label) editor.commands.setTextSelection(pos);
    });
    type(editor, marker);
    expect(editor.isActive("taskItem")).toBe(false);
    expect(editor.state.selection.$from.parent.textContent).toBe(marker + label);
    const saved = save({ original, doc: editor.getJSON() });
    expect(saved.verified).toBe(true);
    expect(saved.source).toBe(source.replace(label, "\\" + marker + label));
    const reopened = createEditor(saved.source);
    expect(reopened.editor.state.doc.textContent).toBe(editor.state.doc.textContent);
    expect(save({ original: reopened.original, doc: reopened.editor.getJSON() }).source).toBe(saved.source);
    expect(editor.commands.undo()).toBe(true);
    expect(editor.state.doc.eq(before)).toBe(true);
  });
}

test.each(["[x] ", "[X] "])("table headers and cells keep '- %s' as checkbox text on save", marker => {
  const { editor, original } = createEditor("| Header |\n| --- |\n| Row |\n");
  for (const label of ["Header", "Row"]) {
    editor.state.doc.descendants((node, pos) => {
      if (node.text === label) editor.commands.setTextSelection(pos);
    });
    type(editor, "- " + marker);
  }
  const result = save({ original, doc: editor.getJSON() });
  expect(parse(result.source).doc.textContent).toBe(marker + "Header" + marker + "Row");
});
