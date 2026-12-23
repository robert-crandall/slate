import type { Editor, Range } from "@tiptap/core";
import { changeLink, linkTarget } from "./labeled-link";

export function closeLinkEditor() {
  const dialog = document.querySelector<HTMLDialogElement>("dialog.link-editor");
  dialog?.close();
  dialog?.remove();
}

export function openLinkEditor(editor: Editor, slash?: Range) {
  if (!editor.isEditable || document.querySelector("dialog.link-editor")) return;
  const { doc, selection } = editor.state;
  const target = linkTarget(editor.state, slash);
  if (!target) return;

  const template = document.querySelector<HTMLTemplateElement>("#link-editor")!;
  const dialog = template.content.querySelector("dialog")!.cloneNode(true) as HTMLDialogElement;
  const form = dialog.querySelector("form")!;
  const text = form.querySelector<HTMLInputElement>("[name=text]")!;
  const url = form.querySelector<HTMLInputElement>("[name=url]")!;
  const remove = form.querySelector<HTMLButtonElement>("[name=remove]")!;
  const error = form.querySelector('[role="alert"]')!;
  text.value = target.text;
  text.readOnly = !target.marks;
  form.querySelector("small")!.hidden = !text.readOnly;
  url.value = target.link?.attrs.href ?? "";
  remove.hidden = !target.link;

  function cancel() {
    closeLinkEditor();
    editor.view.focus();
  }

  const commit = (removeLink: boolean) => {
    if (!dialog.open) return;
    if (!editor.isEditable || editor.state.doc !== doc || !editor.state.selection.eq(selection)) {
      closeLinkEditor();
      return;
    }
    const tr = changeLink(editor.state, target, removeLink ? null : { text: text.value, url: url.value });
    if (!tr) {
      error.textContent = text.value.trim() ? "Enter a web address, note path, or heading." : "Enter link text.";
      (text.value.trim() ? url : text).focus();
      return;
    }
    closeLinkEditor();
    editor.view.dispatch(tr.scrollIntoView());
    editor.view.focus();
  };

  form.onsubmit = event => {
    event.preventDefault();
    commit(false);
  };
  remove.onclick = () => commit(true);
  form.querySelector<HTMLButtonElement>("[name=cancel]")!.onclick = cancel;
  dialog.oncancel = cancel;
  dialog.onkeydown = event => {
    if (event.key === "Escape" && !event.isComposing) {
      event.preventDefault();
      cancel();
    }
  };
  document.body.append(dialog);
  dialog.showModal();
  const field = text.value ? url : text;
  field.focus();
  field.select();
}
