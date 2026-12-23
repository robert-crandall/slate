import { expect, test } from "bun:test";
import { Editor } from "@tiptap/core";
import { parse, save } from "../vendor/lydie-markdown/src/index";
import { buildExtensions } from "./extensions";

function createEditor(source = "") {
  const original = parse(source);
  const editor = new Editor({
    element: null,
    extensions: buildExtensions({
      onOpenWikiLink() {},
      onOpenExternalLink() {},
      onCopyText() {},
      resolveImageSrc: (src) => src,
    }),
    content: original.doc.toJSON(),
  });
  // Unmounted editors don't install the extensions' input rules.
  for (const plugin of editor.extensionManager.plugins) {
    if (plugin.props.handleTextInput) editor.registerPlugin(plugin);
  }
  return { editor, original };
}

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

test("converting a middle bullet keeps siblings, child blocks and the cursor before existing text", () => {
  const { editor, original } = createEditor("- before\n- middle\n  - child\n- after\n");
  editor.state.doc.descendants((node, pos) => {
    if (node.text === "middle") editor.commands.setTextSelection(pos);
  });
  type(editor, "[x] new ");
  const result = save({ original, doc: editor.getJSON() });
  expect(result.verified).toBe(true);
  const expected = parse("- before\n\n* [x] new middle\n  - child\n\n- after\n");
  expect(parse(result.source).doc.toJSON()).toEqual(expected.doc.toJSON());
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

test("table headers and cells keep checkbox markers as text on save", () => {
  const { editor, original } = createEditor("| Header |\n| --- |\n| Row |\n");
  for (const label of ["Header", "Row"]) {
    editor.state.doc.descendants((node, pos) => {
      if (node.text === label) editor.commands.setTextSelection(pos);
    });
    type(editor, "- [x] ");
  }
  const result = save({ original, doc: editor.getJSON() });
  expect(parse(result.source).doc.textContent).toBe("[x] Header[x] Row");
});
