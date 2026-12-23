import { expect, test } from "bun:test";
import { Editor } from "@tiptap/core";
import { undoDepth } from "@tiptap/pm/history";
import { parse, save } from "../vendor/lydie-markdown/src/index";
import { setCodeLanguage } from "./code-language";
import { syntaxKey } from "./code-syntax";
import { buildExtensions } from "./extensions";
import { findPluginKey } from "./find-bar";

function fixture(source: string) {
  let original = parse(source);
  const editor = new Editor({
    element: null,
    extensions: buildExtensions({ onCopyText() {}, resolveImageSrc: src => src }),
    content: original.doc.toJSON(),
  });
  editor.view.updateState(editor.state.reconfigure({ plugins: editor.extensionManager.plugins }));
  function saved() {
    const result = save({ original, doc: editor.getJSON() });
    expect(result.verified).toBe(true);
    original = result.parse;
    return result.source;
  }
  async function highlight() {
    // Run the deferred view hook even though this editor has no DOM.
    const hook = syntaxKey.get(editor.state)!.spec.view!(editor.view);
    await new Promise(resolve => setTimeout(resolve, 0));
    hook.destroy?.();
    return syntaxKey.getState(editor.state)!.find().map(({ from, to }) => editor.state.doc.textBetween(from, to));
  }
  return { editor, saved, highlight };
}

test("highlighting a final code block preserves the document, history, selection and save state", async () => {
  const source = "~~~  Js\t  title=\"Foo\"  \r\nconst s = '🐈'; return 12;\r\n~~~";
  const { editor, saved, highlight } = fixture(source);
  let updates = 0;
  editor.on("update", () => updates++);
  const { doc, selection } = editor.state;
  expect(await highlight()).toEqual(expect.arrayContaining(["const", "'🐈'", "return", "12"]));
  expect(editor.state.doc).toBe(doc);
  expect(editor.state.selection).toBe(selection);
  expect(undoDepth(editor.state)).toBe(0);
  expect(updates).toBe(0);
  expect(saved()).toBe(source);
});

test("only tagged code is colored and Find can span multiple syntax tokens", async () => {
  const source = ["", "MyDSL py", "text", "Py"].map(tag => "```" + tag + "\nreturn 42\n```").join("\n\n") +
    "\n\n```js\nconst x = " + "a".repeat(40_000) + "\n```\n\nAfter";
  const { editor, saved, highlight } = fixture(source);
  editor.view.dispatch(editor.state.tr.setMeta(findPluginKey, { query: "return 42" }));
  expect(await highlight()).toEqual(["return", "42"]);
  expect(findPluginKey.getState(editor.state)?.matches).toHaveLength(4);
  expect(saved()).toBe(source);
});

test.each([
  ["sh", "echo 'hi'", "'hi'"], ["TS", "const answer: number = 1", "const"],
  ["jsx", "<div>Hello</div>", "div"], ["tsx", "const view = <span />", "span"],
  ["yML", "answer: true", "true"], ["tf", 'resource "a" "b" {}', '"b"'],
  ["c++", "int main() {}", "int"], ["C#", "public int x;", "public"],
  ["c\\+\\+", "int main() {}", "int"], ["C&#35;", "public int x;", "public"],
])("highlights %s without rewriting its tag", async (tag, body, token) => {
  const source = "```" + tag + "\n" + body + "\n```";
  const { saved, highlight } = fixture(source);
  expect(await highlight()).toContain(token);
  expect(saved()).toBe(source);
});

test("choosing a language in another block keeps pending formatting at the cursor", () => {
  const { editor, saved } = fixture("Type\n\n```js\nx\n```\n\nEnd");
  editor.commands.toggleBold();
  setCodeLanguage(editor, editor.state.doc.firstChild!.nodeSize, "python");
  editor.view.dispatch(editor.state.tr.insertText("Here"));
  expect(saved()).toBe("**Here**Type\n\n```python\nx\n```\n\nEnd");
});

test("editing code, retagging and clearing retain raw metadata and undo independently", () => {
  const source = "~~~~  JS\t  title=\"A&amp;B\" \\*  \r\nx\r\n~~~~\r\n\r\n**After**";
  const { editor, saved } = fixture(source);
  editor.view.dispatch(editor.state.tr.insertText("a", 2));
  const typed = source.replace("x", "xa");
  expect(saved()).toBe(typed);
  setCodeLanguage(editor, 0, "javascript");
  expect(saved()).toBe(typed);
  setCodeLanguage(editor, 0, "python");
  expect(saved()).toBe(typed.replace("JS", "python"));
  editor.view.dispatch(editor.state.tr.insertText("b", 3));
  setCodeLanguage(editor, 0, "");
  expect(saved()).toBe(typed.replace("JS", "text").replace("xa", "xab"));
  for (const expected of [
    typed.replace("JS", "python").replace("xa", "xab"), typed.replace("JS", "python"), typed, source,
  ]) {
    expect(editor.commands.undo()).toBe(true);
    expect(saved()).toBe(expected);
  }
  expect(editor.commands.undo()).toBe(false);
});

test("a language choice targets the requested block, respects read-only and clears to a bare fence", async () => {
  const source = "```MyDSL\nfirst\n```\n\n```\nreturn 2\n```\n\nEnd";
  const { editor, saved, highlight } = fixture(source);
  const pos = editor.state.doc.firstChild!.nodeSize;
  editor.setEditable(false, false);
  setCodeLanguage(editor, pos, "python");
  expect(saved()).toBe(source);
  editor.setEditable(true, false);
  setCodeLanguage(editor, pos, "python");
  expect(saved()).toBe(source.replace("```\nreturn", "```python\nreturn"));
  expect(await highlight()).toContain("return");
  setCodeLanguage(editor, pos, "");
  expect(syntaxKey.getState(editor.state)!.find()).toEqual([]);
  expect(await highlight()).toEqual([]);
  expect(saved()).toBe(source);
  expect(editor.commands.undo()).toBe(true);
  expect(saved()).toContain("```python");
});
