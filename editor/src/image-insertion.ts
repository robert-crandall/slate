import { closeHistory } from "@tiptap/pm/history";
import { Fragment, Slice } from "@tiptap/pm/model";
import { Selection } from "@tiptap/pm/state";
import type { EditorView } from "@tiptap/pm/view";

export type DropPoint = { left: number; top: number };
type Upload = { name?: string; base64: string };

export function escapeImagePercents(src: string) {
  return src.replace(/%(?![0-9a-f]{2})/gi, "%25");
}

function dropPosition(view: EditorView, point: DropPoint) {
  // Finder accepts drops in the web view's padding, outside ProseMirror's hit area.
  const box = view.dom.getBoundingClientRect();
  if (point.top >= box.bottom) return view.state.doc.content.size;
  if (point.top < box.top) return 0;
  const hit = view.posAtCoords({
    left: Math.max(box.left + 1, Math.min(point.left, box.right - 1)),
    top: point.top,
  });
  if (!hit) throw new Error("Could not locate the drop in this note.");
  return hit.pos;
}

function isPNG(file: File) {
  return /\.png$/i.test(file.name) || (file.type === "image/png" && !file.name.includes("."));
}

function isSupportedImage(file: File) {
  return isPNG(file) || /\.(?:jpe?g|gif|webp|svg)$/i.test(file.name);
}

export function imageFiles(data: DataTransfer) {
  const files = Array.from(data.files);
  return files.some(isSupportedImage) ? files : [];
}

function upload(file: File, paste: boolean): Promise<Upload> {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onerror = () => reject(reader.error);
    reader.onload = () => {
      const base64 = String(reader.result).split(",")[1];
      resolve(paste && isPNG(file) ? { base64 } : { name: file.name, base64 });
    };
    reader.readAsDataURL(file);
  });
}

export async function insertImages(
  view: EditorView, input: File[] | string, point: DropPoint | undefined,
  save: (payload: { token: string } | { files: Upload[] }) => Promise<string[] | null>,
) {
  if (!view.editable) return;
  if (typeof input !== "string" && !input.every(isSupportedImage)) {
    throw new Error("Only PNG, JPEG, GIF, WebP, and SVG images are supported.");
  }
  const { doc, selection, schema } = view.state;
  const position = point && dropPosition(view, point);
  const payload = typeof input === "string"
    ? { token: input }
    : { files: await Promise.all(input.map(file => upload(file, !point))) };
  if (view.state.doc !== doc) throw new Error("The note changed before the images could be inserted.");
  const paths = await save(payload);
  if (!paths) return;
  if (view.state.doc !== doc) throw new Error("The note changed while saving images. Files were kept.");

  const images = paths.map(src => schema.nodes.image.create({ src, alt: "" }));
  const slice = new Slice(Fragment.from(images), 0, 0);
  const tr = view.state.tr;
  if (position === undefined) {
    tr.setSelection(selection).replaceSelection(slice);
  } else {
    // A nearby node selection could replace a rule or embed instead of inserting beside it.
    tr.replaceRange(position, position, slice);
    tr.setSelection(Selection.near(tr.doc.resolve(tr.mapping.map(position)), -1));
  }
  view.dispatch(closeHistory(tr).scrollIntoView());
  view.dispatch(closeHistory(view.state.tr));
  if (point && view.editable) view.focus();
}
