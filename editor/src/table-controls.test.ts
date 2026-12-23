import { expect, test } from "bun:test";
import { Editor } from "@tiptap/core";
import { history } from "@tiptap/pm/history";
import { CellSelection } from "@tiptap/pm/tables";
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
