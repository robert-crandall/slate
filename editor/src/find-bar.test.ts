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
  const replace = (text: string, all = false) => replaceMatches(editor, text, all);
  return { editor, find, saved, replace };
}

test("Find spans marks in a block and keeps original offsets after lowercase expansion", () => {
  const { editor, find, saved, replace } = fixture("İ 😀 the **quick** fox\n\n> *Quick* `fo`[x](Guide.md)\n");
  expect(find("  QUICK fox ")).toEqual(["quick fox", "Quick fox"]);
  expect(replace("hare", true)).toBe(2);
  expect(saved()).toBe("İ 😀 the **hare**\n\n> *hare*\n");
  expect(find("i")).toEqual(["İ"]);
  replace("I");
  expect(editor.state.doc.firstChild?.textContent).toBe("I 😀 the hare");
});

test("Replace All cannot reuse part of a lowercased character or split an emoji", () => {
  const { editor, find, replace } = fixture("İİİ 😀");
  expect(find("\u0307i")).toEqual(["İİ"]);
  expect(replace("", true)).toBe(1);
  expect(editor.getText()).toBe("İ 😀");
  expect(find("\uD83D")).toEqual([]);
});

test("Find never joins blocks or searches through non-text nodes", () => {
  const barriers = ["\n\n", "![ab](ab.png)", "![[ab.png]]", "[[ab]]", "  \n", "$x$"];
  const source = barriers.map(barrier => "a" + barrier + "b").join("\n\n") + "\n\nab\n";
  const { find, saved, replace } = fixture(source);
  expect(find("x")).toEqual(["x"]);
  expect(find("ab")).toEqual(["ab"]);
  expect(replace("z", true)).toBe(1);
  expect(saved()).toBe(source.slice(0, -3) + "z\n");
});

test("replacement inherits only the starting marks and preserves the rest of either link", () => {
  const { find, saved, replace } = fixture("[red fox](Guide.md) runs into [the trees](Woods.md)\n");
  find("fox runs");
  replace("hare");
  expect(saved()).toBe("[red hare](Guide.md) into [the trees](Woods.md)\n");
  find("into the");
  replace("past");
  expect(saved()).toBe("[red hare](Guide.md) past[ trees](Woods.md)\n");
  find("hare");
  replace("");
  expect(saved()).toBe("[red ](Guide.md) past[ trees](Woods.md)\n");
});

test("replacing the entire link label keeps its destination", () => {
  const { find, saved, replace } = fixture("[quick fox](Guide.md)\n");
  find("quick fox");
  replace("hare");
  expect(saved()).toBe("[hare](Guide.md)\n");
});

test("Replace advances to the adjacent match even when the inserted suffix overlaps it", () => {
  const { find, saved, replace } = fixture("00[00](Guide.md)\n");
  find("00");
  replace("X0");
  replace("X0");
  expect(saved()).toBe("X0[X0](Guide.md)\n");
});

test("an unchanged replacement steps through the remaining adjacent matches", () => {
  const { find, replace, saved } = fixture("000000");
  find("00");
  replace("X0");
  replace("00");
  replace("Z");
  expect(saved()).toBe("X000Z");
});

test("a selection positions Find without changing which matches Replace All uses", () => {
  const { editor, replace, saved } = fixture("0000");
  editor.view.dispatch(editor.state.tr.setMeta(findPluginKey, { query: "00", advanceFrom: 2 }));
  expect(replace("X", true)).toBe(2);
  expect(saved()).toBe("XX");
});

test("bare URLs stay literal during replacement and do not block later edits", () => {
  const { editor, find, replace } = fixture("site\n\nfox");
  find("site");
  expect(replace("https://example.com")).toBe(1);
  expect(editor.state.doc.firstChild?.firstChild?.marks).toEqual([]);
  find("fox");
  expect(replace("hare")).toBe(1);
  expect(editor.getText()).toBe("https://example.com\n\nhare");
});

test("replacing identical text advances without clearing redo", () => {
  const { editor, find, replace } = fixture("fox fox");
  editor.view.dispatch(editor.state.tr.insertText("!", 8));
  editor.commands.undo();
  find("fox");
  replace("fox");
  expect(findPluginKey.getState(editor.state)?.activeIndex).toBe(1);
  expect(editor.commands.redo()).toBe(true);
  expect(editor.getText()).toBe("fox fox!");
});

test("Markdown and substitution syntax round-trip as literal replacement text", () => {
  const { find, saved, replace } = fixture("before X after\n");
  find("x");
  const replacement = "$1 **bold** [link](Guide.md) ";
  replace(replacement);
  const paragraph = parse(saved()).doc.firstChild!;
  expect(paragraph.textContent).toBe("before " + replacement + " after");
  expect(paragraph.childCount).toBe(1);
  expect(paragraph.firstChild?.marks).toEqual([]);
});

test("deleting a word leaves the rest of the bold span intact", () => {
  const { editor, find, replace } = fixture("**very important**");
  find("very");
  expect(replace("")).toBe(1);
  expect(editor.getText()).toBe(" important");
  expect(editor.state.doc.firstChild?.firstChild?.marks[0].type.name).toBe("bold");
  expect(editor.commands.undo()).toBe(true);
  expect(editor.getText()).toBe("very important");
});

test("lowercasing a phrase ignores marks but retains the existing case distinction", () => {
  const { find } = fixture("Ο**Σ** σ ς");
  expect(find("ΟΣ")).toEqual(["ΟΣ"]);
  expect(find("σ")).toEqual(["σ"]);
});

test("Replace All changes both sides without touching atoms or hard breaks", () => {
  const source = "fox![fox](fox.png)fox![[fox.png]]fox[[fox]]fox  \nfox\n\n![[fox.png]]\n\nfox";
  const { editor, find, replace } = fixture(source);
  const protectedNodes = () => {
    const nodes: unknown[] = [];
    editor.state.doc.descendants(node => {
      if (node.isAtom && !node.isText) nodes.push(node.toJSON());
    });
    return nodes;
  };
  const before = protectedNodes();
  expect(before).toHaveLength(5);
  expect(find("fox")).toHaveLength(6);
  expect(replace("", true)).toBe(6);
  expect(protectedNodes()).toEqual(before);
  expect(find("fox")).toEqual([]);
});

test("an unrelated unsaved trailing break does not block replacement", () => {
  const { editor, find, replace } = fixture("x\n\nfox");
  editor.view.dispatch(editor.state.tr.insert(2, editor.schema.nodes.hardBreak.create()));
  find("fox");
  expect(replace("hare")).toBe(1);
  expect(editor.state.doc.firstChild?.lastChild?.type.name).toBe("hardBreak");
  expect(editor.state.doc.lastChild?.textContent).toBe("hare");
});

test("Replace All takes one snapshot and undoes separately from adjacent typing on both sides", () => {
  const { editor, find, replace } = fixture("aa");
  editor.view.dispatch(editor.state.tr.insertText("a", 3));
  find("a");
  expect(replace("aa", true)).toBe(3);
  expect(editor.getText()).toBe("aaaaaa");
  editor.view.dispatch(editor.state.tr.insertText("!", 7));
  for (const expected of ["aaaaaa", "aaa", "aa"]) {
    expect(editor.commands.undo()).toBe(true);
    expect(editor.getText()).toBe(expected);
  }
});
