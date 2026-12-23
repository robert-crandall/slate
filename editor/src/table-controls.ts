import type { Editor } from "@tiptap/core";
import { Table } from "@tiptap/extension-table";
import { closeHistory } from "@tiptap/pm/history";
import { Fragment, Slice, type Node } from "@tiptap/pm/model";
import { Selection, type EditorState, type Transaction } from "@tiptap/pm/state";
import {
  addColumnAfter, addColumnBefore, addRowAfter, addRowBefore, cellAround, CellSelection,
  deleteColumn, deleteRow, deleteTable, isInTable, selectedRect, TableMap,
} from "@tiptap/pm/tables";

// Flatten spans before prosemirror-tables builds a map or fits a paste into a selection.
export function normalizePastedTables(slice: Slice, state: EditorState): Slice {
  const { tableRow, tableHeader, tableCell } = state.schema.nodes;
  function rectangular(rows: readonly Node[]): Fragment {
    const target = isInTable(state) ? selectedRect(state) : null;
    // Limit extra cells across the whole grid, not just each individual span.
    const physicalWidth = rows.reduce((max, row) => Math.max(max, row.childCount), 1);
    const limit = physicalWidth + Math.floor(10_000 / Math.max(rows.length, target?.map.height ?? 0));
    const occupiedUntil: number[] = [];
    const grid: (readonly Node[])[] = [];
    let width = physicalWidth;
    for (const [r, row] of rows.entries()) {
      const cells: Node[] = [];
      let c = 0;
      for (const cell of row.children) {
        while (occupiedUntil[c] > r) c++;
        cells[c] = cell;
        const { colspan, rowspan } = cell.attrs;
        const across = Number.isSafeInteger(colspan) && colspan > 0 && colspan <= 1000 ? colspan : 1;
        // HTML rowspan=0 means through the last row, not a zero-height cell.
        const down = Number.isSafeInteger(rowspan) && rowspan > 0 ? rowspan : 1;
        for (let i = 0; i < across; i++) occupiedUntil[c + i] = rowspan === 0 ? rows.length : r + down;
        c += across;
        if (c > limit) break;
      }
      grid.push(cells);
      width = Math.max(width, c);
      if (width > limit) {
        // Ignore pathological spans rather than dropping any of the original cells.
        width = physicalWidth;
        grid.length = 0;
        break;
      }
    }
    const lines = grid.length ? grid : rows.map(row => row.children);
    return Fragment.fromArray(lines.map((line, r) => {
      const type = (target?.top ?? 0) + r === 0 ? tableHeader : tableCell;
      return tableRow.create(null, Array.from({ length: width }, (_, c) => {
        const header = target ? target.table.firstChild!.maybeChild(target.left + c) : lines[0][c];
        const attrs = { align: header?.attrs.align ?? null };
        return line[c] ? type.create(attrs, line[c].content) : type.createAndFill(attrs)!;
      }));
    }));
  }

  function visit(content: Fragment): Fragment {
    let result = content;
    content.forEach((node, _, i) => {
      if (!node.isLeaf) {
        const inner = visit(node.content);
        if (inner !== node.content) result = result.replaceChild(i, node.copy(inner));
      }
    });
    const first = result.firstChild?.type;
    const spans = (cell: Node) => cell.attrs.colspan !== 1 || cell.attrs.rowspan !== 1;
    if (first === tableRow && result.content.some(row => row.children.some(spans))) {
      return rectangular(result.content);
    }
    if (content === slice.content && (first === tableCell || first === tableHeader) && result.content.some(spans)) {
      return rectangular([tableRow.create(null, result)]).firstChild!.content;
    }
    return result;
  }
  const content = visit(slice.content);
  return content === slice.content ? slice : new Slice(content, slice.openStart, slice.openEnd);
}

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
  addAttributes() {
    return { ...this.parent?.(), markdownDelimiter: { default: null, rendered: false, parseHTML: () => null } };
  },
  addKeyboardShortcuts() {
    return {
      ...this.parent?.(),
      Tab: () => this.editor.isEditable && (
        this.editor.commands.goToNextCell() || runTableCommand(this.editor, "tab")
      ),
    };
  },
});
