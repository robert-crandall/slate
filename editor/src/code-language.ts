import { findParentNodeClosestToPos, type Editor } from "@tiptap/core";
import { closeHistory } from "@tiptap/pm/history";
import type { Node } from "@tiptap/pm/model";
import { languageFor, languages } from "./code-syntax";

const choices = [{ label: "Plain text", tag: "", aliases: ["text", "txt", "plaintext"] }, ...languages];

export function languageBlockAt(doc: Node, pos: number) {
  const node = doc.nodeAt(pos);
  if (node?.type !== doc.type.schema.nodes.codeBlock) return;
  // Markdown tables flatten blocks to inline content on save.
  if (findParentNodeClosestToPos(doc.resolve(pos), parent => parent.type === doc.type.schema.nodes.table)) return;
  return node;
}

export function setCodeLanguage(editor: Editor, pos: number, tag: string) {
  if (!editor.isEditable) return;
  const { state, view } = editor;
  const node = languageBlockAt(state.doc, pos);
  if (!node) return;
  const info: string = node.attrs.language ?? "";
  if (tag && languageFor(info)?.tag === tag) return;

  const [, prefix, suffix] = /^([ \t]*)[^ \t]*([\s\S]*)$/.exec(info)!;
  // A bare metadata suffix would be parsed as a language on the next load.
  const next = tag || (suffix.trim() ? "text" : "");
  const language = next ? prefix + next + suffix : null;
  if (language === node.attrs.language) return;
  view.dispatch(closeHistory(state.tr.setNodeAttribute(pos, "language", language).setStoredMarks(state.storedMarks)));
  view.dispatch(closeHistory(editor.state.tr));
}

export function closeLanguagePicker() {
  const dialog = document.querySelector<HTMLDialogElement>("dialog.code-language-picker");
  dialog?.close();
  dialog?.remove();
}

export function openLanguagePicker(editor: Editor, pos: number) {
  if (!editor.isEditable || document.querySelector("dialog.code-language-picker")) return false;
  const { doc } = editor.state;
  const node = languageBlockAt(doc, pos);
  if (!node) return false;
  const current = languageFor(node.attrs.language)?.tag ?? "";
  const template = document.querySelector<HTMLTemplateElement>("#code-language-picker")!;
  const dialog = template.content.querySelector("dialog")!.cloneNode(true) as HTMLDialogElement;
  const input = dialog.querySelector("input")!;
  const list = dialog.querySelector<HTMLElement>('[role="listbox"]')!;
  let results = choices;
  let active = 0;

  function select(index: number) {
    active = index;
    input.removeAttribute("aria-activedescendant");
    for (const option of list.children) {
      const selected = option === list.children[index];
      option.setAttribute("aria-selected", String(selected));
      if (selected) {
        input.setAttribute("aria-activedescendant", option.id);
        option.scrollIntoView({ block: "nearest" });
      }
    }
  }

  function finish(tag?: string) {
    if (!dialog.open) return;
    closeLanguagePicker();
    if (editor.state.doc !== doc || !editor.isEditable) return;
    if (tag !== undefined) setCodeLanguage(editor, pos, tag);
    editor.view.focus();
  }

  function filter() {
    const query = input.value.trim().toLowerCase();
    results = choices.filter(({ label, aliases }) =>
      label.toLowerCase().includes(query) || aliases.some(alias => alias.includes(query)));
    list.replaceChildren(...results.map(({ label, tag }, index) => {
      const option = document.createElement("div");
      option.id = "code-language-" + index;
      option.setAttribute("role", "option");
      option.textContent = label;
      option.onmousedown = event => event.preventDefault();
      option.onclick = () => finish(tag);
      return option;
    }));
    dialog.querySelector("small")!.hidden = results.length !== 0;
    select(Math.max(0, results.findIndex(choice => query ? choice.aliases.includes(query) : choice.tag === current)));
  }

  dialog.querySelector("button")!.onclick = () => finish();
  dialog.oncancel = () => finish();
  input.oninput = filter;
  input.onkeydown = event => {
    if (event.isComposing || event.keyCode === 229) return;
    if (event.key === "Escape") {
      event.preventDefault();
      finish();
    } else if (event.key === "Enter" && results.length) {
      event.preventDefault();
      finish(results[active].tag);
    } else if ((event.key === "ArrowDown" || event.key === "ArrowUp") && results.length) {
      event.preventDefault();
      const delta = event.key === "ArrowDown" ? 1 : -1;
      select((active + delta + results.length) % results.length);
    }
  };
  document.body.append(dialog);
  dialog.showModal();
  filter();
  input.focus();
  return true;
}
