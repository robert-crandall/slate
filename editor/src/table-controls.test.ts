import { expect, test } from "bun:test";
import { Editor } from "@tiptap/core";
import { history, redo, undo } from "@tiptap/pm/history";
import { Fragment, Slice } from "@tiptap/pm/model";
import { CellSelection, tableEditing } from "@tiptap/pm/tables";
import { parse, save } from "../vendor/lydie-markdown/src/index";
import { buildExtensions } from "./extensions";
import { runTableCommand, tableTarget } from "./table-controls";

function fixture(source: string) {
  const original = parse(source);
  const editor = new Editor({
    element: null,
    extensions: buildExtensions({ onCopyText() {}, resolveImageSrc: src => src }),
    content: original.doc.toJSON(),
  });
  editor.registerPlugin(history());
  editor.registerPlugin(tableEditing());
  const cells: number[] = [];
  editor.state.doc.descendants((node, pos) => {
    if (node.type.name === "tableHeader" || node.type.name === "tableCell") cells.push(pos);
  });
  function select(anchor: number, head?: number) {
    if (head === undefined) editor.commands.setTextSelection(cells[anchor] + 2);
    else editor.view.dispatch(editor.state.tr.setSelection(
      CellSelection.create(editor.state.doc, cells[anchor], cells[head]),
    ));
  }
  function markdown() {
    const result = save({ original, doc: editor.getJSON() });
    expect(result.verified).toBe(true);
    return result.source;
  }
  return { editor, select, markdown };
}

function pasteTable(editor: Editor, rows: [string, { colspan?: number; rowspan?: number }?][][]) {
  const { table, tableRow, tableHeader, tableCell, paragraph } = editor.schema.nodes;
  const pasted = table.create(null, rows.map((row, r) => tableRow.create(null, row.map(([text, attrs]) => {
    const type = r === 0 ? tableHeader : tableCell;
    return type.create(attrs, paragraph.create(null, editor.schema.text(text)));
  }))));
  let slice = new Slice(Fragment.from(pasted), 0, 0);
  const plugins = editor.extensionManager.plugins;
  for (const plugin of plugins) {
    if (plugin.props.transformPasted) slice = plugin.props.transformPasted.call(plugin, slice, editor.view, false);
  }
  if (!plugins.some(plugin => plugin.props.handlePaste?.call(plugin, editor.view, {} as ClipboardEvent, slice))) {
    editor.view.dispatch(editor.state.tr.replaceSelection(slice));
  }
}

test("paste into a table keeps cells after a span in their logical columns", () => {
  const { editor, select, markdown } = fixture("H|I|J\n---|---|---:\nx|y|z\n");
  select(3);
  pasteTable(editor, [[["A", { colspan: 2 }], ["C"]]]);
  expect(markdown()).toBe("H|I|J\n---|---|---:\n| A |  | C |\n");
  editor.commands.setTextSelection(editor.state.doc.content.size - 4);
  expect(tableTarget(editor)?.rect.left).toBe(2);
  runTableCommand(editor, "center");
  expect(markdown()).toBe("H|I|J\n| --- | --- | :---: |\n| A |  | C |\n");
});

test("oversized paste spans cannot allocate unbounded rows or columns", () => {
  const { editor, markdown } = fixture("");
  pasteTable(editor, [[["A", { colspan: 999999999, rowspan: 999999999 }], ["B"]]]);
  expect(markdown()).toBe("| A | B |\n| --- | --- |\n");
});

test("column edits pair intraword emphasis and keep escaped angle links", () => {
  const link = "<https://x.test/?a\\|b>";
  const { editor, markdown } = fixture("| __H__ _I_ | J |\n| --- | --- |\n| a**b**c *d*e | " + link + " |\n");
  runTableCommand(editor, "addColumnRight");
  expect(markdown()).toBe("| __H__ _I_ |  | J |\n| --- | --- | --- |\n| a**b**c *d*e |  | " + link + " |\n");
});

test("column edits keep adjacent bold and italic delimiters separate", () => {
  const { editor, markdown } = fixture("A|B\n---|---\n__Status:__*open*|y\n");
  runTableCommand(editor, "addColumnRight");
  expect(markdown()).toBe("| A |  | B |\n| --- | --- | --- |\n| __Status:__*open* |  | y |\n");
});

test.each([
  ["_x_", "__Status:__*open*"],
  ["_x_", "**Status:**_open_`P1`"],
  ["*x*", "**Status:**_open_`P1`"],
  ["_x_", "*see*https://example.com"],
])("adding a column preserves emphasis in %s and %s", (header, cell) => {
  const { editor, markdown } = fixture(`${header}|B\n---|---\n${cell}|y\n`);
  runTableCommand(editor, "addColumnRight");
  expect(markdown()).toBe(`| ${header} |  | B |\n| --- | --- | --- |\n| ${cell} |  | y |\n`);
});

test.each([
  ["*x*|B\n---|---\n**Status:**_open_|a&#64;example.org\n", 2, "a@example.org"],
  ["_x_|B\n---|---\n*see*https://example.com|y\n[https://example.com]|z\n", 0, "[https://example.com]"],
  ["_x_|B\n---|---\n*see*https://example.com|y\nz|[https://example.com]\\|\n", 2, "[https://example.com]|"],
] as const)("adding a column retains GFM autolinks in %s", (source, column, text) => {
  const { editor, markdown } = fixture(source);
  runTableCommand(editor, "addColumnRight");
  const table = parse(markdown()).doc.firstChild!;
  expect(table.firstChild!.childCount).toBe(3);
  expect(table.lastChild!.child(column).textContent).toBe(text);
});

test.each([
  ["deleteColumn", 0, "A|B\n---|---\n**Status:**_open_|y\n"],
  ["deleteRow", 2, "A|B\n---|---\n**Status:**_open_|y\n"],
  ["deleteTable", 0, "A|B\n---|---\n**Status:**_open_|y\n"],
  ["deleteColumn", 0, "| A |\n| --- |\n| **Status:**_open_ |\n"],
  ["deleteColumn", 2, "A|B\n---|---\n**Status:**_open_<https://example.com>|y\n"],
  ["deleteTable", 0, "A|B\n---|---\n**Status:**_open_<https://example.com>|y\n"],
  ["deleteTable", 0, "Before\n\nA|B\n---|---\n**Status:**_open_<https://example.com>|y\n\nAfter\n"],
] as const)("undoing %s after autosave restores adjacent emphasis (case %#)", (command, cell, original) => {
  const { editor, select } = fixture(original);
  select(cell);
  expect(runTableCommand(editor, command)).toBe(true);
  const autosave = save({ original, doc: editor.getJSON() });
  expect(autosave.verified).toBe(true);
  expect(autosave.source).not.toContain("Status");
  expect(editor.commands.undo()).toBe(true);
  const restored = save({ original: autosave.parse, doc: editor.getJSON() });
  expect(restored.verified).toBe(true);
  expect(restored.source).toBe(original);
});

test("history restores plain filenames without disabling autolink when typing", () => {
  const original = "A|B\n---|---\nguide.md|open\nx|y\n";
  const { editor, select } = fixture(original);
  // Unmounted editors skip both the plugin set and the extension dispatch chain.
  editor.view.updateState(editor.state.reconfigure({ plugins: editor.extensionManager.plugins }));
  const dispatch = editor.extensionManager.dispatchTransaction(tr => editor.view.dispatch(tr));
  select(2);
  runTableCommand(editor, "deleteRow");
  const deleted = save({ original, doc: editor.getJSON() });
  expect(deleted.source).toBe("A|B\n---|---\nx|y\n");
  expect(undo(editor.state, dispatch)).toBe(true);
  const restored = save({ original: deleted.parse, doc: editor.getJSON() });
  expect(restored.source).toBe(original);
  expect(redo(editor.state, dispatch)).toBe(true);
  const again = save({ original: restored.parse, doc: editor.getJSON() });
  expect(again.source).toBe(deleted.source);
  undo(editor.state, dispatch);
  select(3);
  dispatch(editor.state.tr.insertText("now "));
  expect(save({ original: again.parse, doc: editor.getJSON() }).source)
    .toBe("A|B\n---|---\n| guide.md | now open |\nx|y\n");
  const typed = "example.com ";
  dispatch(editor.state.tr.insertText(typed));
  const { from } = editor.state.selection;
  expect(editor.state.doc.rangeHasMark(from - typed.length, from - 1, editor.schema.marks.link)).toBe(true);
});

test.each(["**Status:**_open_<https://example.com>", "__Size:__*12*px", "**Status**_[[Plan]]_"])(
  "undo after autosave restores the exact row containing %s without reverting later edits", cell => {
    const original = `A|B\n---|---\n${cell}|open\nx|y\n`;
    const { editor, select } = fixture(original);
    select(2);
    runTableCommand(editor, "deleteRow");
    const deleted = save({ original, doc: editor.getJSON() });
    expect(deleted.source).toBe("A|B\n---|---\nx|y\n");
    expect(editor.commands.undo()).toBe(true);
    const restored = save({ original: deleted.parse, doc: editor.getJSON() });
    expect(restored.verified).toBe(true);
    expect(restored.source).toBe(original);
    editor.commands.redo();
    const again = save({ original: restored.parse, doc: editor.getJSON() });
    editor.commands.undo();
    select(4);
    editor.view.dispatch(editor.state.tr.insertText("new "));
    const edited = save({ original: again.parse, doc: editor.getJSON() });
    expect(edited.verified).toBe(true);
    expect(edited.source).toBe(original.replace("x|y", "| new x | y |"));
  },
);

test("promoting a short row fills the header without rewriting the next row", () => {
  const { editor, markdown } = fixture("A|B\n---|---\n| x |\ny|z\n");
  runTableCommand(editor, "deleteRow");
  expect(markdown()).toBe("| x |  |\n---|---\ny|z\n");
});

test("alignment and row insertion preserve short rows including missing aligned cells", () => {
  const { editor, select, markdown } = fixture("A|B\n---|---:\n| x |\n");
  select(2);
  runTableCommand(editor, "center");
  expect(markdown()).toBe("A|B\n| :---: | ---: |\n| x |\n");
  runTableCommand(editor, "addRowBelow");
  expect(markdown()).toBe("A|B\n| :---: | ---: |\n| x |\n|  |  |\n");
});

test.each([[2, "| x | y |"], [4, "x|y"]] as const)("deleting duplicate at cell %i keeps the other spelling", (cell, line) => {
  const { editor, select, markdown } = fixture("A|B\n---|---\nx|y\n| x | y |\n");
  select(cell);
  runTableCommand(editor, "deleteRow");
  expect(markdown()).toBe("A|B\n---|---\n" + line + "\n");
});

test("deleting the first of two equivalent tables preserves the second table's spacing", () => {
  const padded = "| A | B |\n| ---- | ---- |\n| x | y |\n";
  const { editor, markdown } = fixture("A|B\n---|---\nx|y\n\n" + padded);
  runTableCommand(editor, "deleteTable");
  expect(markdown()).toBe(padded);
});

test.each([
  ["none", "*A*|B\n---|---\nx|y\n\n_A_|B\n:---|---\nx|y\n", "_A_|B\n| --- | --- |\nx|y\n"],
  ["deleteColumn", "*A*|B\n---|---\n\n_A_|B|C\n---|---|---\n", "| _A_ | B |\n| --- | --- |\n"],
  [
    "none",
    "> A|B\n> ---|---\n> x|y\n>\n> &#65; | B\n> :---|---\n> x  |  y\n",
    "> &#65; | B\n> | --- | --- |\n> x  |  y\n",
  ],
] as const)("deleting the first table after autosaving %s keeps the survivor verbatim (case %#)", (command, original, survivor) => {
  const { editor, select } = fixture(original);
  select(4);
  runTableCommand(editor, command);
  const autosave = save({ original, doc: editor.getJSON() });
  expect(autosave.verified).toBe(true);
  expect(autosave.source).toEndWith(survivor);
  select(0);
  runTableCommand(editor, "deleteTable");
  const result = save({ original: autosave.parse, doc: editor.getJSON() });
  expect(result.verified).toBe(true);
  expect(result.source).toBe(survivor);
});

test("inserting an equivalent table before the original keeps the original spelling in place", () => {
  const original = "A|B\n---|---\nx|y\n";
  const { editor, markdown } = fixture(original);
  const duplicate = parse("| A | B |\n---|---\nx|y\n").doc.firstChild!;
  editor.view.dispatch(editor.state.tr.insert(0, editor.schema.nodeFromJSON(duplicate.toJSON())));
  expect(markdown()).toBe("| A | B |\n| --- | --- |\n| x | y |\n\n" + original);
});

test("column edits preserve escaped rich cell contents and untouched blocks", () => {
  const start = "*  Before  \r\n\r\n";
  const end = "\r\nOther|Table\r\n:-|--:\r\n1|2\r\n";
  const wiki = "[[Plan\\|a\\|b]] ![[img.png\\|300x200]] `a\\|b`";
  const links = '![a\\|b](p\\|ic.png "c\\|d") [x\\|y](a\\|b.md "t\\|u")';
  const { editor, select, markdown } = fixture(start + "A|B\r\n:-|--:\r\n" + wiki + "|" + links + "\r\n" + end);
  select(3);
  expect(runTableCommand(editor, "addColumnLeft")).toBe(true);
  expect(markdown()).toBe(start + "| A |  | B |\r\n| :--- | --- | ---: |\r\n| " + wiki + " |  | " + links + " |\r\n" + end);
  expect(editor.state.selection.$from.parent.textContent).toBe("");
});

test("row edits splice compact lines and promote the first surviving row to header", () => {
  const source = "A|B\r\n:----|----:\r\nx|y  \r\nC|D\r\ne|f\r\n";
  const { editor, select, markdown } = fixture(source);
  select(5, 2);
  runTableCommand(editor, "addRowAbove");
  expect(markdown()).toBe(source.replace("x|y", "|  |  |\r\nx|y"));
  editor.commands.undo();
  runTableCommand(editor, "addRowBelow");
  expect(markdown()).toBe(source.replace("e|f", "|  |  |\r\ne|f"));
  editor.commands.undo();
  select(3, 0);
  expect(runTableCommand(editor, "addRowAbove")).toBe(false);
  runTableCommand(editor, "deleteRow");
  expect(markdown()).toBe("C|D\r\n:----|----:\r\ne|f\r\n");
  expect(editor.state.selection.$from.node(-1).type.name).toBe("tableHeader");
  expect(editor.state.selection.$from.parent.textContent).toBe("C");
});

test("alignment changes all selected columns, including headers, without losing the range", () => {
  const { editor, select, markdown } = fixture("A|B|C\n| --- | --- | ---: |\nx|y|z\n1|2|3\n");
  select(7, 3);
  for (const [command, marker] of [["left", ":---"], ["center", ":---:"], ["right", "---:"], ["none", "---"]]) {
    runTableCommand(editor, command);
    expect(markdown()).toBe("A|B|C\n| " + marker + " | " + marker + " | ---: |\nx|y|z\n1|2|3\n");
    expect(editor.state.selection).toBeInstanceOf(CellSelection);
  }
  runTableCommand(editor, "addColumnRight");
  expect(markdown()).toContain("| x | y |  | z |");
  editor.commands.undo();
  runTableCommand(editor, "deleteColumn");
  expect(markdown()).toBe("| C |\n| ---: |\n| z |\n| 3 |\n");
  expect(editor.state.selection.$from.parent.textContent).toBe("z");
});

test("Tab navigates and appends one aligned body row after a header-only table", () => {
  const { editor, markdown } = fixture("| H | I |\n| :---: | ---: |\n");
  function tab(shiftKey = false) {
    const key = { key: "Tab", shiftKey } as KeyboardEvent;
    expect(editor.extensionManager.plugins.some(plugin =>
      plugin.props.handleKeyDown?.call(plugin, editor.view, key),
    )).toBe(true);
  }
  runTableCommand(editor, "addColumnLeft");
  expect(editor.state.selection.$from.node(-1).type.name).toBe("tableHeader");
  editor.commands.undo();
  tab();
  expect(editor.state.selection.$from.parent.textContent).toBe("I");
  tab(true);
  expect(editor.state.selection.$from.parent.textContent).toBe("H");
  tab();
  tab();
  expect(markdown()).toBe("| H | I |\n| :---: | ---: |\n|  |  |\n");
  expect(editor.state.selection.$from.node(-1).attrs.align).toBe("center");
  editor.commands.undo();
  expect(editor.state.doc.firstChild!.childCount).toBe(1);
});

test("typing on both sides of a column alignment undoes separately", () => {
  const { editor, markdown } = fixture("| H |\n| --- |\n| x |\n");
  editor.view.dispatch(editor.state.tr.insertText("a"));
  runTableCommand(editor, "center");
  editor.view.dispatch(editor.state.tr.insertText("b"));
  expect(markdown()).toBe("| abH |\n| :---: |\n| x |\n");
  editor.commands.undo();
  expect(markdown()).toBe("| aH |\n| :---: |\n| x |\n");
  editor.commands.undo();
  expect(markdown()).toBe("| aH |\n| --- |\n| x |\n");
  editor.commands.undo();
  expect(markdown()).toBe("| H |\n| --- |\n| x |\n");
});

test.each(["deleteTable", "deleteRow", "deleteColumn"])("%s removes a final axis in one undoable edit", command => {
  const source = "Before\n\nA|B\n---|---\nx|y\n\nAfter\n";
  const { editor, select, markdown } = fixture(source);
  select(0, 3);
  expect(runTableCommand(editor, command)).toBe(true);
  expect(markdown()).toBe("Before\n\nAfter\n");
  expect(tableTarget(editor)).toBeNull();
  editor.commands.undo();
  expect(markdown()).toBe(source);
});

test("a stale target, read-only editor or selection outside a cell cannot delete a table", () => {
  const source = "A|B\n---|---\nx|y\n\nEnd\n";
  const { editor, select, markdown } = fixture(source);
  const id = tableTarget(editor)!.id;
  select(2);
  expect(runTableCommand(editor, "deleteTable", id)).toBe(false);
  editor.setEditable(false, false);
  expect(runTableCommand(editor, "deleteTable")).toBe(false);
  editor.setEditable(true, false);
  editor.commands.setTextSelection(editor.state.doc.content.size - 1);
  expect(runTableCommand(editor, "deleteTable")).toBe(false);
  expect(markdown()).toBe(source);
});
