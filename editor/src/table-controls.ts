import type { Editor } from "@tiptap/core";
import { Table } from "@tiptap/extension-table";
import { closeHistory } from "@tiptap/pm/history";
import { Selection, type Transaction } from "@tiptap/pm/state";
import {
  addColumnAfter, addColumnBefore, addRowAfter, addRowBefore, cellAround, CellSelection,
  deleteColumn, deleteRow, deleteTable, selectedRect, TableMap,
} from "@tiptap/pm/tables";

export function tableTarget(editor: Editor) {
  if (!editor.isEditable) return null;
  const { selection } = editor.state;
  if (!(selection instanceof CellSelection)) {
    const cell = cellAround(selection.$from);
    if (!cell || cell.pos !== cellAround(selection.$to)?.pos) return null;
  }
  const rect = selectedRect(editor.state);
  const { tableStart, top, bottom, left, right, map } = rect;
  const id = [tableStart, top, bottom, left, right, map.width, map.height].join(":");
  return { rect, id };
}

export function runTableCommand(editor: Editor, command: string, targetID?: string) {
  const target = tableTarget(editor);
  if (!target || (targetID !== undefined && target.id !== targetID)) return false;
  const { tableStart, top, bottom, left, right, map, table } = target.rect;
  const { state, view } = editor;
  let row = top, col = left;

  function commit(tr: Transaction) {
    if (!tr.docChanged) return;
    view.dispatch(closeHistory(tr).setMeta("preventAutolink", true).scrollIntoView());
    view.dispatch(closeHistory(editor.state.tr));
  }

  function finish(tr: Transaction, alignment?: string | null) {
    // PM copies cell types from neighbours, but Markdown always has one header
    // and one alignment per column (including for pasted tables made of td's).
    const updated = tr.doc.nodeAt(tableStart - 1)!;
    const header = command === "deleteRow" ? table.firstChild! : updated.firstChild!;
    const layout = TableMap.get(updated);
    updated.forEach((line, offset, r) => {
      const type = r === 0 ? state.schema.nodes.tableHeader : state.schema.nodes.tableCell;
      line.forEach((cell, cellOffset, c) => {
        const pos = offset + 1 + cellOffset;
        const align = alignment !== undefined && c >= left && c < right
          ? alignment : header.maybeChild(c)?.attrs.align ?? null;
        if (cell.type !== type || cell.attrs.align !== align) {
          tr.setNodeMarkup(tableStart + pos, type, { ...cell.attrs, align });
        }
      });
    });
    if (alignment !== undefined) {
      // Changing cell markup doesn't move the text or the selection endpoints.
      tr.setSelection(Selection.fromJSON(tr.doc, state.selection.toJSON()));
    } else {
      const pos = tableStart + layout.positionAt(row, col, updated);
      tr.setSelection(Selection.near(tr.doc.resolve(pos + 1)));
    }
    commit(tr);
  }

  switch (command) {
    case "addRowAbove": return top > 0 && addRowBefore(state, finish);
    case "addRowBelow":
    case "tab":
      row = bottom;
      if (command === "tab") col = 0;
      return addRowAfter(state, finish);
    case "addColumnLeft": return addColumnBefore(state, finish);
    case "addColumnRight":
      col = right;
      return addColumnAfter(state, finish);
    case "deleteRow":
      if (bottom - top === map.height) return deleteTable(state, commit);
      if (bottom === map.height) row--;
      return deleteRow(state, finish);
    case "deleteColumn":
      if (right - left === map.width) return deleteTable(state, commit);
      if (right === map.width) col--;
      return deleteColumn(state, finish);
    case "deleteTable": return deleteTable(state, commit);
    case "left":
    case "center":
    case "right":
    case "none":
      finish(state.tr, command === "none" ? null : command);
      return true;
    default: return false;
  }
}

export const MarkdownTable = Table.extend({
  addKeyboardShortcuts() {
    return {
      ...this.parent?.(),
      Tab: () => this.editor.isEditable && (
        this.editor.commands.goToNextCell() || runTableCommand(this.editor, "tab")
      ),
    };
  },
});
