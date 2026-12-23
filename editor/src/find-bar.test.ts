import { expect, test } from "bun:test";
import { Editor } from "@tiptap/core";
import { parse, save } from "../vendor/lydie-markdown/src/index";
import { buildExtensions } from "./extensions";
import { findPluginKey, replaceMatches } from "./find-bar";

function fixture(source: string) {
  const original = parse(source);
  const editor = new Editor({
    element: null,
    extensions: buildExtensions({ onCopyText() {}, resolveImageSrc: src => src }),
    content: original.doc.toJSON(),
  });
  editor.view.updateState(editor.state.reconfigure({ plugins: editor.extensionManager.plugins }));
  function find(query: string) {
    editor.view.dispatch(editor.state.tr.setMeta(findPluginKey, { query, activeIndex: 0 }));
    return findPluginKey.getState(editor.state)!.matches.map(({ from, to }) => editor.state.doc.textBetween(from, to));
  }
  function saved() {
    const result = save({ original, doc: editor.getJSON() });
    expect(result.verified).toBe(true);
    return result.source;
  }
  return { editor, find, saved };
}

test("Find spans marks in a block and keeps original offsets after lowercase expansion", () => {
  const { editor, find, saved } = fixture("İ 😀 the **quick** fox\n\n> *Quick* `fo`[x](Guide.md)\n");
  expect(find("  QUICK fox ")).toEqual(["quick fox", "Quick fox"]);
  expect(replaceMatches(editor, "hare", true)).toBe(2);
  expect(saved()).toBe("İ 😀 the **hare**\n\n> *hare*\n");
  expect(find("i")).toEqual(["İ"]);
  replaceMatches(editor, "I", false);
  expect(editor.state.doc.firstChild?.textContent).toBe("I 😀 the hare");
});

test("Replace All cannot reuse part of a lowercased character or split an emoji", () => {
  const { editor, find } = fixture("İİİ 😀");
  expect(find("\u0307i")).toEqual(["İİ"]);
  expect(replaceMatches(editor, "", true)).toBe(1);
  expect(editor.getText()).toBe("İ 😀");
  expect(find("\uD83D")).toEqual([]);
});

test("Find never joins blocks or searches through non-text nodes", () => {
  const barriers = ["\n\n", "![ab](ab.png)", "![[ab.png]]", "[[ab]]", "  \n", "$x$"];
  const source = barriers.map(barrier => "a" + barrier + "b").join("\n\n") + "\n\nab\n";
  const { editor, find, saved } = fixture(source);
  expect(find("x")).toEqual(["x"]);
  expect(find("ab")).toEqual(["ab"]);
  expect(replaceMatches(editor, "z", true)).toBe(1);
  expect(saved()).toBe(source.slice(0, -3) + "z\n");
});

test("replacement inherits only the starting marks and preserves the rest of either link", () => {
  const { editor, find, saved } = fixture("[red fox](Guide.md) runs into [the trees](Woods.md)\n");
  find("fox runs");
  replaceMatches(editor, "hare", false);
  expect(saved()).toBe("[red hare](Guide.md) into [the trees](Woods.md)\n");
  find("into the");
  replaceMatches(editor, "past", false);
  expect(saved()).toBe("[red hare](Guide.md) past[ trees](Woods.md)\n");
  find("hare");
  replaceMatches(editor, "", false);
  expect(saved()).toBe("[red ](Guide.md) past[ trees](Woods.md)\n");
});

test("replacing the entire link label keeps its destination", () => {
  const { editor, find, saved } = fixture("[quick fox](Guide.md)\n");
  find("quick fox");
  replaceMatches(editor, "hare", false);
  expect(saved()).toBe("[hare](Guide.md)\n");
});

test("Replace advances to the adjacent match even when the inserted suffix overlaps it", () => {
  const { editor, find, saved } = fixture("00[00](Guide.md)\n");
  find("00");
  replaceMatches(editor, "X0", false);
  replaceMatches(editor, "X0", false);
  expect(saved()).toBe("X0[X0](Guide.md)\n");
});

test("replacing identical text advances without clearing redo", () => {
  const { editor, find } = fixture("fox fox");
  editor.view.dispatch(editor.state.tr.insertText("!", 8));
  editor.commands.undo();
  find("fox");
  replaceMatches(editor, "fox", false);
  expect(findPluginKey.getState(editor.state)?.activeIndex).toBe(1);
  expect(editor.commands.redo()).toBe(true);
  expect(editor.getText()).toBe("fox fox!");
});

test("Markdown and substitution syntax round-trip as literal replacement text", () => {
  const { editor, find, saved } = fixture("before X after\n");
  find("x");
  const replacement = "$1 **bold** [link](Guide.md) ";
  replaceMatches(editor, replacement, false);
  const paragraph = parse(saved()).doc.firstChild!;
  expect(paragraph.textContent).toBe("before " + replacement + " after");
  expect(paragraph.childCount).toBe(1);
  expect(paragraph.firstChild?.marks).toEqual([]);
});

test("replacing with a URL does not autolink the inserted text", () => {
  const { editor, find } = fixture("before X after");
  find("X");
  replaceMatches(editor, "https://example.com ", false);
  expect(editor.state.doc.firstChild?.textContent).toBe("before https://example.com  after");
  expect(editor.state.doc.rangeHasMark(0, editor.state.doc.content.size, editor.schema.marks.link)).toBe(false);
});

test("Replace All takes one snapshot and undoes separately from adjacent typing on both sides", () => {
  const { editor, find } = fixture("aa");
  editor.view.dispatch(editor.state.tr.insertText("a", 3));
  find("a");
  expect(replaceMatches(editor, "aa", true)).toBe(3);
  expect(editor.getText()).toBe("aaaaaa");
  editor.view.dispatch(editor.state.tr.insertText("!", 7));
  for (const expected of ["aaaaaa", "aaa", "aa"]) {
    expect(editor.commands.undo()).toBe(true);
    expect(editor.getText()).toBe(expected);
  }
});
