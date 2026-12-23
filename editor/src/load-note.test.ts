import { expect, test } from "bun:test";
import { Editor } from "@tiptap/core";
import { history } from "@tiptap/pm/history";
import StarterKit from "@tiptap/starter-kit";
import { parse } from "../vendor/lydie-markdown/src/index";
import { loadNoteContent } from "./load-note";

function createEditor() {
  const editor = new Editor({
    element: null,
    extensions: [StarterKit],
    content: parse("").doc.toJSON(),
  });
  // Unmounted editors don't install StarterKit's ProseMirror plugins.
  editor.registerPlugin(history());
  return editor;
}

test("undo cannot blank the first note", () => {
  const editor = createEditor();
  loadNoteContent(editor, parse("First"));
  expect(editor.commands.undo()).toBe(false);
  expect(editor.getText()).toBe("First");
});

test("undo cannot restore the previous note or its edits", () => {
  const editor = createEditor();
  loadNoteContent(editor, parse("First"));
  editor.view.dispatch(editor.state.tr.insertText("!", 6));
  loadNoteContent(editor, parse("Second"));
  expect(editor.commands.undo()).toBe(false);
  expect(editor.getText()).toBe("Second");
});

test("edits undo and redo within a note, but redo cannot cross a reload", () => {
  const editor = createEditor();
  loadNoteContent(editor, parse("Note"));
  editor.view.dispatch(editor.state.tr.insertText("!", 5));
  expect(editor.commands.undo()).toBe(true);
  expect(editor.getText()).toBe("Note");
  expect(editor.commands.undo()).toBe(false);
  expect(editor.commands.redo()).toBe(true);
  expect(editor.getText()).toBe("Note!");

  expect(editor.commands.undo()).toBe(true);
  loadNoteContent(editor, parse("Note"));
  expect(editor.commands.redo()).toBe(false);
  expect(editor.getText()).toBe("Note");
});
