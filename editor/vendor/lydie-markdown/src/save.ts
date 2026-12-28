import type { Node } from "prosemirror-model";

// Splice-preserving save: re-emit only the blocks that changed and copy every other block's bytes
// (markers, indentation, line endings, trailing whitespace, blank lines) from the original source.
import { align } from "./align";
import { deepEqual, editYaml, serializeFrontmatter, splitFrontmatter } from "./frontmatter";
import type { Properties } from "./frontmatter";
import { fingerprint, importDoc, normalizeForMarkdown, rowIds, taskFromBullet } from "./normalize";
import type { DocInput } from "./normalize";
import { detectEol, parse, parseFragment, rememberParse } from "./parse";
import type { Fallback, ParseResult, Span } from "./parse";
import { schema } from "./schema";
import {
  BULLETS,
  blankSeparator,
  isList,
  listMarkerOf,
  serializeBlock,
  serializeBody,
  serializeListItem,
  serializeTable,
  type SerializeCtx,
} from "./serialize";

export type SaveInput = {
  // The parse of the source the document was loaded from (or the source itself).
  original: ParseResult | string;
  // The edited document, in this package's schema or the editor's (same names), as a node or JSON.
  doc: DocInput;
  // New frontmatter properties. Omit (undefined) to keep the frontmatter bytes as they are.
  properties?: Properties | null;
};

export type SaveResult = {
  source: string;
  // True when re-parsing `source` gives back the edited document. False means a serializer bug:
  // the content is still all there, but some block will read back differently.
  verified: boolean;
  // The parse of `source` (the verification's): the `original` for the next save of this text.
  parse: ParseResult;
};

// recurse: splice inside changed containers too. blankGaps: put a blank line between a changed block
// and its neighbours even where the original had none (a paragraph that replaced a thematic break
// must not turn the next `---` into a setext underline). aggressive: escape all punctuation.
type Options = { recurse: boolean; aggressive: boolean; blankGaps: boolean; taskRuns?: { used: boolean } };

const CONTAINERS = new Set([
  "doc",
  "blockquote",
  "callout",
  "bulletList",
  "orderedList",
  "taskList",
  "listItem",
  "taskItem",
  "footnoteDefinition",
  "directive",
  "columnList",
  "column",
]);

export function save(input: SaveInput): SaveResult {
  return saveWith(input, true);
}

// `save` that verifies by parsing the whole output, for tests that check the two agree.
export function saveVerifiedInFull(input: SaveInput): SaveResult {
  return saveWith(input, false);
}

// The live editor keeps its row IDs across saves, including when a rewritten row
// now looks identical to another one. Keep that identity out of the shared parse cache.
type DeletedSource = Map<string, { node: Node; text: string; prefix: string }>;
const MAX_DELETED_BLOCKS = 100;
const savedTables = new WeakMap<ParseResult, { doc: Node; deleted: DeletedSource }>();

function historyKey(node: Node) {
  if (node.type === schema.nodes.tableRow) return rowIds.get(node);
  const id = rowIds.get(node.firstChild!);
  return id && `table:${id}:${node.firstChild!.childCount}`;
}

function rememberDeleted(deleted: DeletedSource, node: Node, text: string, prefix: string) {
  const key = historyKey(node);
  if (!key) return;
  deleted.set(key, { node, text, prefix });
  if (deleted.size > MAX_DELETED_BLOCKS) deleted.delete(deleted.keys().next().value!);
}

// A row ID survives edits. Only reuse source for the exact content and container.
function restoredSource(deleted: DeletedSource, node: Node, prefix: string) {
  const key = historyKey(node);
  if (!key) return;
  const old = deleted.get(key);
  if (!old || old.prefix !== prefix || !old.node.eq(node)) return;
  deleted.delete(key);
  return old.text;
}

function containsTable(node: Node): boolean {
  return node.type === schema.nodes.table || (!node.isTextblock && node.children.some(containsTable));
}

function saveWith(input: SaveInput, regions: boolean): SaveResult {
  const original = typeof input.original === "string" ? parse(input.original) : input.original;
  const edited = normalized(importDoc(input.doc));
  const previous = savedTables.get(original);
  const origDoc = previous?.doc ?? normalized(original.doc);
  let deleted = new Map(previous?.deleted);
  const head = frontmatterText(original, input.properties);
  const hasFrontmatter = head !== "" && head !== "\uFEFF";

  function verified(result: ParseResult): SaveResult {
    if (deleted.size || containsTable(edited)) {
      result = { ...result };
      savedTables.set(result, { doc: edited, deleted });
    }
    return { source: result.source, verified: true, parse: result };
  }

  const editedAfterDrop = origDoc.childCount !== original.doc.childCount && !origDoc.eq(edited);
  const recursive = { recurse: true, aggressive: false, blankGaps: false };
  const taskRuns = { used: false };
  const attempts: (Options | null)[] = [
    { ...recursive, taskRuns },
    recursive,
    { recurse: false, aggressive: false, blankGaps: false },
    { recurse: false, aggressive: false, blankGaps: true },
    { recurse: false, aggressive: true, blankGaps: true },
  ];
  // Dropped blocks can leave unsafe gaps even between unchanged neighbors.
  // If no splice verifies, keep the full rewrite instead of the first failed splice.
  if (editedAfterDrop) attempts.push(null);
  let first: ParseResult | null = null;
  for (const options of attempts) {
    // Retry ordinary recursive splicing only if a task run failed verification.
    if (options === recursive) {
      if (!taskRuns.used) continue;
      deleted = new Map(previous?.deleted);
    }
    const layout: Layout = { pieces: [], seams: [] };
    const text = options
      ? body(original, origDoc, edited, { ...options, deleted }, layout)
      : serializeBody(edited, original.eol);
    // A frontmatter-only file can end immediately after its closing fence.
    const separator = text && hasFrontmatter && !/[\r\n]$/.test(head) ? original.eol : "";
    const source = head + separator + text;
    const bodyStart = head.length + separator.length;
    const usedTaskRun = options?.taskRuns?.used;
    if (source === original.source && !editedAfterDrop) {
      const matches = verify(original, bodyStart, edited, input.properties);
      if (!matches && usedTaskRun) continue;
      return { source, verified: matches, parse: original };
    }
    const quick = regions && !editedAfterDrop
      ? verifyRegions(original, source, bodyStart, layout, edited, input.properties)
      : null;
    if (quick) {
      rememberParse(quick);
      return verified(quick);
    }
    let reparsed = parse(source);
    // A reused opening rule can become a YAML fence when an edit adds a closing fence.
    if (reparsed.frontmatter && !hasFrontmatter) {
      reparsed = parse(source.replace("---", "***"));
    }
    if (verify(reparsed, bodyStart, edited, input.properties)) return verified(reparsed);
    if (!options) return { source: reparsed.source, verified: false, parse: reparsed };
    // A failed task splice can turn a literal checkbox into a task on reopen.
    if (!usedTaskRun) first ??= reparsed;
  }
  return { source: first!.source, verified: false, parse: first! };
}

// Block by block, so the fingerprints of the reparsed blocks are there when this parse is the
// next save's original.
function verify(
  reparsed: ParseResult,
  bodyStart: number,
  edited: Node,
  properties: Properties | null | undefined,
): boolean {
  if (reparsed.body.from !== bodyStart) return false;
  const doc = normalized(reparsed.doc);
  if (doc.childCount !== edited.childCount) return false;
  for (let i = 0; i < doc.childCount; i++) {
    if (fingerprint(doc.child(i)) !== fingerprint(edited.child(i))) return false;
  }
  // The unchanged header was copied verbatim. Its YAML aliases can form cycles.
  return properties === undefined || deepEqual(reparsed.properties ?? {}, properties ?? {});
}

// The normalised form of a parsed document, kept with it: a parse is the original of every save
// until the next one, and normalising builds new nodes, whose fingerprints would be taken again.
const normalizedDocs = new WeakMap<Node, Node>();

function normalized(doc: Node): Node {
  let out = normalizedDocs.get(doc);
  if (!out) {
    out = normalizeForMarkdown(doc);
    normalizedDocs.set(doc, out);
  }
  return out;
}

function frontmatterText(original: ParseResult, properties: Properties | null | undefined): string {
  const { source, frontmatter } = original;
  const bodyStart = original.body.from;
  const unchanged = source.slice(0, bodyStart);
  if (properties === undefined) return unchanged;
  const before = original.properties ?? {};
  const after = properties ?? {};
  if (deepEqual(before, after) && (frontmatter === null || frontmatter.properties !== null))
    return unchanged;
  const bom = source.startsWith("\uFEFF") ? "\uFEFF" : "";
  if (Object.keys(after).length === 0) return bom;
  if (!frontmatter) return bom + serializeFrontmatter(after, original.eol);
  if (frontmatter.properties === null) {
    throw new Error(
      `@lydie/markdown: cannot edit invalid frontmatter (${frontmatter.error ?? "unknown error"})`,
    );
  }
  const yaml = source.slice(frontmatter.yamlFrom, frontmatter.yamlTo);
  return (
    source.slice(0, frontmatter.yamlFrom) +
    editYaml(yaml, frontmatter.properties, after, original.eol) +
    source.slice(frontmatter.yamlTo, bodyStart)
  );
}

// The top-level pieces of a save's body as written, for verifying only what changed. Offsets are
// in the body (the output after the frontmatter). A piece is clean when it is an original block,
// byte for byte, standing for an unchanged block; seams[i] (between pieces i - 1 and i) is clean
// when those are consecutive original blocks with their original gap.
export type Layout = {
  pieces: Array<{ orig: number | null; from: number; to: number; clean: boolean }>;
  seams: boolean[];
};

// Verifies a save's output by parsing only the runs of pieces that changed, each with an
// unchanged neighbour on both sides, and builds the output's parse from the original's other
// blocks. Null when that cannot be relied on; the caller then parses the whole output.
//
// Why a run can be parsed alone: a top-level block that is unchanged, with its original gap
// before it, starts as it did in the original (every block before it closed), and so do the
// blocks after it up to the next change. Parsing from the clean neighbour before a run therefore
// starts in the state the whole parse has there; the run's text decides how it reads; and the
// clean neighbour after it, read as the same block, closes the run off from what follows. The
// exceptions are document-wide: link reference and footnote definitions (any `]:` sends the
// save to the full check), and frontmatter (checked on its own). Both ends of a run must be at a
// line start, which embeds on one line are not.
export function verifyRegions(
  original: ParseResult,
  source: string,
  bodyStart: number,
  layout: Layout,
  edited: Node,
  properties: Properties | null | undefined,
): ParseResult | null {
  const { pieces, seams } = layout;
  const n = pieces.length;
  const kids = original.body.children;
  if (n === 0 || n !== edited.childCount || !kids) return null;
  if (source.includes("]:", bodyStart)) return null;
  const frontmatter = splitFrontmatter(source);
  const start = frontmatter ? frontmatter.to : source.startsWith("\uFEFF") ? 1 : 0;
  if (start !== bodyStart) return null;
  if (properties !== undefined && !deepEqual(frontmatter?.properties ?? {}, properties ?? {})) return null;

  // Runs of pieces to parse: the changed ones and both sides of a changed seam, plus a clean
  // neighbour each side (one that is not needed is clean, and so are its seams).
  const need = pieces.map((p) => !p.clean);
  for (let i = 1; i < n; i++) if (!seams[i]) need[i - 1] = need[i] = true;
  const runs: Array<[number, number]> = [];
  for (let k = 0; k < n; k++) {
    if (!need[k]) continue;
    let e = k;
    while (e + 1 < n && need[e + 1]) e++;
    const from = Math.max(0, k - 1);
    const to = Math.min(n - 1, e + 1);
    const last = runs[runs.length - 1];
    if (last && last[1] >= from) last[1] = to;
    else runs.push([from, to]);
    k = e;
  }

  const bodyLength = source.length - bodyStart;
  const isEol = (c: string | undefined) => c === "\n" || c === "\r";
  const parsedRuns = new Map<number, { run: [number, number]; at: number; parse: ParseResult }>();
  for (const run of runs) {
    const [s, e] = run;
    const from = s === 0 ? 0 : pieces[s]!.from;
    const to = e === n - 1 ? bodyLength : pieces[e]!.to;
    if (from > 0 && !isEol(source[bodyStart + from - 1])) return null;
    if (to < bodyLength && !isEol(source[bodyStart + to])) return null;
    const fragment = parseFragment(source.slice(bodyStart + from, bodyStart + to));
    const spans = fragment.body.children;
    if (!spans || spans.length !== e - s + 1) return null;
    const doc = normalized(fragment.doc);
    if (doc.childCount !== spans.length) return null;
    for (let j = 0; j < doc.childCount; j++) {
      if (fingerprint(doc.child(j)) !== fingerprint(edited.child(s + j))) return null;
    }
    parsedRuns.set(s, { run, at: bodyStart + from, parse: fragment });
  }

  // The output's parse: the original's blocks where nothing changed, moved to where they are now.
  const byBlock = fallbacksByBlock(original);
  if (!byBlock) return null;
  const blocks: Node[] = [];
  const spans: Span[] = [];
  const fallbacks: Fallback[] = [];
  for (let i = 0; i < n; i++) {
    const parsedRun = parsedRuns.get(i);
    if (parsedRun) {
      const { run, at, parse: fragment } = parsedRun;
      fragment.doc.forEach((child) => blocks.push(child));
      for (const span of fragment.body.children!) spans.push(shiftSpan(span, at));
      for (const f of fragment.fallbacks)
        fallbacks.push({ ...f, from: f.from + at, to: f.to + at });
      i = run[1];
      continue;
    }
    const orig = pieces[i]!.orig!;
    const span = kids[orig]!;
    const by = bodyStart + pieces[i]!.from - span.from;
    blocks.push(original.doc.child(orig));
    spans.push(shiftSpan(span, by));
    for (const f of byBlock[orig] ?? [])
      fallbacks.push(by ? { ...f, from: f.from + by, to: f.to + by } : f);
  }
  return {
    source,
    doc: original.doc.type.create(null, blocks),
    properties: frontmatter ? frontmatter.properties : null,
    frontmatter,
    body: { from: bodyStart, to: source.length, children: spans },
    eol: detectEol(source),
    fallbacks,
  };
}

function shiftSpan(span: Span, by: number): Span {
  if (by === 0) return span;
  const out: Span = { from: span.from + by, to: span.to + by };
  if (span.children) out.children = span.children.map((c) => shiftSpan(c, by));
  if (span.hints) out.hints = span.hints;
  return out;
}

// The original's fallbacks by the top-level block they are in, in their order; null if one is
// in none.
function fallbacksByBlock(original: ParseResult): Fallback[][] | null {
  const kids = original.body.children!;
  const out: Fallback[][] = [];
  for (const f of original.fallbacks) {
    let lo = 0;
    let hi = kids.length - 1;
    while (lo <= hi) {
      const mid = (lo + hi) >> 1;
      if (kids[mid]!.from <= f.from) lo = mid + 1;
      else hi = mid - 1;
    }
    if (hi < 0 || f.to > kids[hi]!.to) return null;
    (out[hi] ??= []).push(f);
  }
  return out;
}

function body(
  original: ParseResult,
  origDoc: Node,
  edited: Node,
  options: Options & { deleted: DeletedSource },
  layout: Layout,
): string {
  const { source, body: span, eol } = original;
  if (!span.children) {
    if (edited.childCount === 1 && edited.firstChild!.type === schema.nodes.table) {
      const restored = restoredSource(options.deleted, edited.firstChild!, "");
      if (restored !== undefined) return restored + eol;
    }
    const fresh = serializeBody(edited, eol);
    return fresh === "" ? source.slice(span.from) : fresh;
  }
  if (origDoc.childCount !== original.doc.childCount) {
    if (origDoc.eq(edited)) return source.slice(span.from);
    // Normalize each block separately so alignment keeps one position per source span.
    origDoc = original.doc.type.create(null, original.doc.children.map(normalized));
  }
  if (origDoc.childCount !== span.children.length) return serializeBody(edited, eol);
  return spliceContainer(edited, origDoc, span, {
    source,
    eol,
    prefix: "",
    fileStart: span.from === 0,
    layout,
    ...options,
  });
}

type SpliceCtx = Options & {
  deleted: DeletedSource;
  source: string;
  eol: string;
  prefix: string;
  fileStart?: boolean;
  // Filled for the top level only.
  layout?: Layout;
};

function canRecurse(e: Node, o: Node, span: Span, options: Options): boolean {
  if (!options.recurse || !span.children || e.type !== o.type) return false;
  if (!CONTAINERS.has(e.type.name)) return false;
  if (span.children.length !== o.childCount) return false;
  if (e.type === schema.nodes.taskItem || e.type === schema.nodes.callout) return true;
  return deepEqual(e.attrs, o.attrs);
}

// The absolute prefix of continuation lines of this container's children.
function childPrefixOf(node: Node, span: Span, ctx: SpliceCtx): string {
  const { source } = ctx;
  const kids = span.children!;
  if (kids.length >= 2) {
    const gap = source.slice(kids[0]!.to, kids[1]!.from);
    const nl = Math.max(gap.lastIndexOf("\n"), gap.lastIndexOf("\r"));
    if (nl !== -1) return gap.slice(nl + 1);
  }
  const pre = source.slice(span.from, kids[0]!.from);
  const nl = Math.max(pre.lastIndexOf("\n"), pre.lastIndexOf("\r"));
  if (nl !== -1) return pre.slice(nl + 1);
  switch (node.type.name) {
    case "blockquote":
    case "callout":
      return ctx.prefix + (/[ \t]$/.test(pre) ? pre : pre + " ");
    case "listItem":
    case "taskItem": {
      const m = /^([-*+]|\d{1,9}[.)])([ \t]*)/.exec(pre);
      if (!m) return ctx.prefix + "  ";
      const ws = m[2]!.length === 0 || m[2]!.length > 4 ? " " : m[2]!;
      return ctx.prefix + " ".repeat(m[1]!.length) + ws;
    }
    case "footnoteDefinition":
      return ctx.prefix + "    ";
    default:
      return ctx.prefix;
  }
}

// The marker for a re-serialised item: the original item's own marker if it had one, otherwise
// one in the style of the list's first item.
function itemMarker(
  list: Node,
  span: Span,
  origIndex: number | null,
  index: number,
  ctx: SpliceCtx,
): string {
  const kids = span.children!;
  const markerOf = (k: number) =>
    /^(?:[-*+]|\d{1,9}[.)])[ \t]*/.exec(ctx.source.slice(kids[k]!.from, kids[k]!.to))?.[0];
  if (origIndex !== null) {
    const m = markerOf(origIndex);
    if (m) return m.length > 0 && !/[ \t]$/.test(m) ? m + " " : m;
  }
  if (list.type === schema.nodes.orderedList) {
    const delimiter = span.hints?.delimiter ?? ".";
    return `${((list.attrs.start as number | null) ?? 1) + index}${delimiter} `;
  }
  return `${span.hints?.bullet ?? "-"} `;
}

// Use row IDs only to break alignment ties. Copy from the current source, never the editor hint.
function distinguishTableDuplicates(orig: Node, edited: Node, a: string[], b: string[]) {
  const sides = [[orig, a], [edited, b]] as const;
  const duplicates = new Set<string>();
  for (const [parent, keys] of sides) {
    const seen = new Set<string>();
    parent.forEach((node, _, i) => {
      if (node.type !== schema.nodes.table && node.type !== schema.nodes.tableRow) return;
      const key = keys[i]!;
      if (seen.has(key)) duplicates.add(key);
      seen.add(key);
    });
  }
  if (!duplicates.size) return;
  for (const [parent, keys] of sides) {
    parent.forEach((node, _, i) => {
      if (!duplicates.has(keys[i]!)) return;
      keys[i] += node.type === schema.nodes.table
        ? JSON.stringify(node.children.map(row => rowIds.get(row)))
        : rowIds.get(node) ?? "";
    });
  }
}

function spliceTable(edited: Node, orig: Node, span: Span, ctx: SerializeCtx, { source, deleted }: SpliceCtx): string {
  if (edited.firstChild!.childCount !== orig.firstChild!.childCount) {
    // Column edits move cells. Table-wide emphasis hints may not be valid in every cell.
    const cells = new Map<Node, string>();
    const keys = (row: Node) => row.children.map(cell => fingerprint(cell.firstChild!));
    edited.forEach((row, _, r) => {
      const spans = span.children?.[r]?.children;
      if (!spans) return;
      const a = keys(orig.child(r)), b = keys(row);
      for (const op of align(a, b, a.map(() => "cell"), b.map(() => "cell"))) {
        if (op.kind !== "keep") continue;
        const { from, to } = spans[op.a]!;
        cells.set(row.child(op.b), source.slice(from, to));
      }
    });
    return serializeTable(edited, ctx, cells);
  }
  // Alignment belongs to the delimiter line, and a promoted body row can keep its spelling.
  const fresh = serializeTable(edited, ctx);
  const before = source.slice(span.from, span.to).split(/(\r\n?|\n)/);
  const after = fresh.split(/(\r\n?|\n)/);
  if (before.length !== orig.childCount * 2 + 1 || after.length !== edited.childCount * 2 + 1) return fresh;
  const keys = (table: Node) => table.children.map(row =>
    JSON.stringify(row.children.map(cell => cell.content.toJSON())),
  );
  const a = keys(orig), b = keys(edited);
  distinguishTableDuplicates(orig, edited, a, b);
  // The split keeps line endings, and the delimiter follows row zero.
  const line = (row: number) => row === 0 ? 0 : 2 * (row + 1);
  for (const op of align(a, b, a.map(() => "row"), b.map(() => "row"))) {
    // An adjacent edit can pair a deleted or restored row with a changed one.
    if (a.length > b.length && (op.kind === "delete" || op.kind === "change") && op.a > 0) {
      rememberDeleted(deleted, orig.child(op.a), before[line(op.a)]!, ctx.prefix);
    }
    if ((op.kind === "insert" || op.kind === "change") && op.b > 0) {
      const restored = restoredSource(deleted, edited.child(op.b), ctx.prefix);
      if (restored !== undefined) after[line(op.b)] = restored;
    }
    if (op.kind !== "keep") continue;
    if (ctx.prefix && (op.a === 0) !== (op.b === 0)) continue;
    const from = line(op.a), to = line(op.b);
    // A short body row is valid, but a header must match the delimiter's width.
    if (op.b === 0 && op.a !== 0 &&
        parseFragment(before[from] + "\n" + before[2]).doc.firstChild?.type !== schema.nodes.table) continue;
    after[to] = before[from]!;
    if (before[from + 1] && after[to + 1]) after[to + 1] = before[from + 1]!;
  }
  if (orig.firstChild!.children.every((cell, i) => cell.attrs.align === edited.firstChild!.child(i).attrs.align)) {
    after[2] = before[2]!;
    if (before[3] && after[3]) after[3] = before[3]!;
  }
  return after.join("");
}

// lo/hi: the original children a piece stands in for. A block that replaced deleted blocks
// occupies their range, so the gaps around that range are reused around it.
type Piece = {
  orig: number | null;
  lo: number | null;
  hi: number | null;
  node: Node;
  text: string | null;
  hintSpan: Span | null;
  recurse: boolean;
  gapBefore?: string;
};

// Match by position unless Enter added items before the shortcut was saved.
function spliceTaskRun(orig: Node, spans: Span[], indices: number[], lists: Piece[], ctx: SpliceCtx) {
  if (!indices.some(index => orig.child(index).type === schema.nodes.bulletList) ||
      !lists.some(list => list.node.type === schema.nodes.taskList)) return;
  const items = indices.flatMap(index => orig.child(index).children.map((node, i) =>
    ({ node, index, i, span: spans[index]!.children?.[i] })));
  const count = lists.reduce((n, p) => n + p.node.childCount, 0);
  if (count < items.length) return;
  const positions = items.map((_, i) => i);
  if (count > items.length) {
    // Only reuse source if the earliest and latest ordered matches agree for every item.
    const edited = lists.flatMap(list => list.node.children);
    const promoted = items.map(({ node }) => {
      const task = node.type === schema.nodes.listItem && taskFromBullet(node);
      return task ? normalized(task) : null;
    });
    const matches = (i: number, j: number) => {
      const old = items[i]!.node, item = edited[j]!;
      return old.eq(item) || promoted[i]?.eq(item) ||
        (old.type === schema.nodes.listItem && item.type === schema.nodes.taskItem && old.content.eq(item.content));
    };
    let j = 0;
    for (let i = 0; i < items.length; i++) {
      while (j < count && !matches(i, j)) j++;
      if (j === count) return;
      positions[i] = j++;
    }
    j = count - 1;
    for (let i = items.length - 1; i >= 0; i--) {
      while (j > positions[i]! && !matches(i, j)) j--;
      if (j !== positions[i]) return;
      j--;
    }
  }

  const groups = [];
  let offset = 0;
  let position = 0;
  const first = items[0]!, last = items.at(-1)!;
  if (!first.span || !last.span) return;
  const indent = ctx.source.slice(spans[first.index]!.from, first.span.from);
  let firstPrefix = ctx.prefix + indent;
  if (positions[0] !== 0) {
    // Repeat the displaced bullet's own indentation and quotes, never a parent marker.
    let start = first.span.from;
    while (start > 0 && !/[\r\n]/.test(ctx.source[start - 1]!)) start--;
    firstPrefix = ctx.source.slice(start, first.span.from);
    if (!/^[ \t>]*$/.test(firstPrefix)) return;
  }
  let taskChanged = lists.some(list => list.orig === null && list.node.type === schema.nodes.taskList);
  for (const list of lists) {
    // Anchor an inserted-only group to the next original, or the last one at the end of the run.
    const start = offset;
    const lo = (items[offset] ?? last).index;
    const lines = [];
    for (const item of list.node.children) {
      const slot = Math.min(offset, items.length - 1);
      const { node: old, index, i, span } = items[slot]!;
      if (!span) return;
      const prev = items[slot - 1]?.span;
      const gap = prev ? ctx.source.slice(prev.to, span.from) : ctx.eol + firstPrefix;
      const inserted = position !== positions[offset];
      const firstLine = position === 0;
      position++;
      if (inserted) {
        // Continue tightly, leaving the full original gap for the following item.
        const eol = /\r\n?|\n/.exec(gap)?.[0] ?? ctx.eol;
        const prefix = gap.slice(Math.max(gap.lastIndexOf("\n"), gap.lastIndexOf("\r")) + 1);
        const text = serializeListItem(item, "- ", { ...ctx, eol, prefix });
        lines.push({ gap: firstLine ? indent : eol + prefix, text, inserted });
        continue;
      }
      offset++;
      const text = ctx.source.slice(span.from, span.to);
      const line = { gap: firstLine ? indent : gap, text, inserted: false };
      lines.push(line);
      if (old.eq(item)) continue;
      if (old.type !== schema.nodes.listItem || item.type !== schema.nodes.taskItem) return;
      taskChanged = true;
      const promoted = taskFromBullet(old);
      if (promoted && normalized(promoted).eq(item)) continue;

      // More text may have been typed after the shortcut but before this save.
      line.inserted = true;
      if (!old.content.eq(item.content)) {
        if (!span.children) {
          const marker = itemMarker(orig.child(index), spans[index]!, i, i, ctx);
          line.text = serializeListItem(item, marker, ctx);
          continue;
        }
        if (promoted) return;
        line.text = spliceContainer(old.copy(item.content), old, span, ctx);
      }
      line.text = line.text.replace(/^[-*+][ \t]*/, prefix =>
        prefix.padEnd(2) + (item.attrs.checked ? "[x] " : "[ ] "));
    }
    const hi = offset > start ? items[offset - 1]!.index : lo;
    groups.push({ list, lines, lo, hi });
  }
  if (!taskChanged) return;
  ctx.taskRuns!.used = true;

  // Adjacent lists need different markers. Minimize rewritten untouched lines,
  // favoring the original plain bullets on ties.
  const costs: number[][] = [];
  for (const { list, lines } of groups) {
    const prev = costs.at(-1);
    costs.push(BULLETS.map((marker, i) => {
      const changed = lines.filter(line => !line.inserted && line.text[0] !== marker).length;
      const cost = changed * (items.length + 1) + (list.node.type === schema.nodes.bulletList ? changed : 0);
      return cost + (prev ? Math.min(...prev.filter((_, j) => i !== j)) : 0);
    }));
  }
  let next = -1;
  for (let i = groups.length - 1; i >= 0; i--) {
    const { list, lines, lo, hi } = groups[i]!;
    const choices = costs[i]!;
    if (next >= 0) choices[next] = Infinity;
    next = choices.indexOf(Math.min(...choices));
    const marker = BULLETS[next]!;
    list.lo = lo;
    list.hi = hi;
    if (i > 0) list.gapBefore = lines[0]!.gap;
    list.text = lines.map((line, j) => (i === 0 || j > 0 ? line.gap : "") + marker + line.text.slice(1)).join("");
  }
  lists.at(-1)!.text += ctx.source.slice(last.span.to, spans[last.index]!.to);
}

function spliceContainer(edited: Node, orig: Node, span: Span, ctx: SpliceCtx): string {
  const { source, eol } = ctx;
  const kids = span.children!;
  const childPrefix = childPrefixOf(orig, span, ctx);
  const isListContainer = isList(orig);
  const listGap =
    isListContainer && kids.length >= 2 ? source.slice(kids[0]!.to, kids[1]!.from) : null;

  let pre = source.slice(span.from, kids[0]!.from);
  if (edited.type === schema.nodes.taskItem) {
    const toggled = edited.attrs.checked !== orig.attrs.checked;
    if (toggled) pre = pre.replace(/\[[ \txX]\]/, edited.attrs.checked ? "[x]" : "[ ]");
    const empty = edited.firstChild!.content.size === 0;
    if (empty && (toggled || orig.firstChild!.content.size > 0)) pre = pre.replace(/\][ \t]*$/, "] ");
    else if (!empty && pre.endsWith("]")) pre += " ";
  } else if (edited.type === schema.nodes.callout && !deepEqual(edited.attrs, orig.attrs)) {
    const at = pre.indexOf("[!");
    const lineEnd = pre.search(/\r\n|\n|\r/);
    const fold = (edited.attrs.fold as string | null) ?? "";
    const title = (edited.attrs.title as string | null) ?? "";
    if (at !== -1 && lineEnd !== -1) {
      pre = `${pre.slice(0, at)}[!${edited.attrs.kind as string}]${fold}${title ? " " + title : ""}${pre.slice(lineEnd)}`;
    }
  }
  const post = source.slice(kids[kids.length - 1]!.to, span.to);

  const origFps: string[] = [];
  const origTypes: string[] = [];
  orig.forEach((c) => {
    origFps.push(fingerprint(c));
    origTypes.push(c.type.name);
  });
  const editFps: string[] = [];
  const editTypes: string[] = [];
  edited.forEach((c) => {
    editFps.push(fingerprint(c));
    editTypes.push(c.type.name);
  });

  if (origTypes.includes("table")) distinguishTableDuplicates(orig, edited, origFps, editFps);
  const ops = align(origFps, editFps, origTypes, editTypes);
  const pieces: Piece[] = [];
  for (let o = 0; o < ops.length; o++) {
    const op = ops[o]!;
    if (op.kind === "delete" || op.kind === "change") {
      const node = orig.child(op.a);
      if (node.type === schema.nodes.table && (op.kind === "delete" ||
          node.firstChild!.childCount > edited.child(op.b).firstChild!.childCount)) {
        const { from, to } = kids[op.a]!;
        rememberDeleted(ctx.deleted, node, source.slice(from, to), childPrefix);
      }
    }
    if (op.kind === "delete") continue;
    if (op.kind === "keep") {
      const k = kids[op.a]!;
      const text = source.slice(k.from, k.to);
      pieces.push({
        orig: op.a,
        lo: op.a,
        hi: op.a,
        node: edited.child(op.b),
        text,
        hintSpan: k,
        recurse: false,
      });
    } else if (op.kind === "change") {
      const k = kids[op.a]!;
      const node = edited.child(op.b);
      const recurse = canRecurse(node, orig.child(op.a), k, ctx);
      pieces.push({ orig: op.a, lo: op.a, hi: op.a, node, text: null, hintSpan: k, recurse });
    } else {
      let lo: number | null = null;
      let hi: number | null = null;
      for (const dir of [-1, 1]) {
        for (let q = o + dir; q >= 0 && q < ops.length; q += dir) {
          const other = ops[q]!;
          if (other.kind === "keep" || other.kind === "change") break;
          if (other.kind === "delete") {
            lo = lo === null ? other.a : Math.min(lo, other.a);
            hi = hi === null ? other.a : Math.max(hi, other.a);
          }
        }
      }
      pieces.push({
        orig: null,
        lo,
        hi,
        node: edited.child(op.b),
        text: null,
        hintSpan: null,
        recurse: false,
      });
    }
  }

  if (ctx.taskRuns && origTypes.includes("bulletList") && editTypes.includes("taskList")) {
    const unordered = (type: string) => type === "bulletList" || type === "taskList";
    const listCtx = { ...ctx, prefix: childPrefix, layout: undefined, fileStart: false };
    let indices: number[] = [];
    let lists: Piece[] = [];
    for (const op of ops) {
      if (("a" in op && !unordered(origTypes[op.a]!)) || ("b" in op && !unordered(editTypes[op.b]!))) {
        if (indices.length && lists.length) spliceTaskRun(orig, kids, indices, lists, listCtx);
        indices = [];
        lists = [];
      } else {
        if ("a" in op) indices.push(op.a);
        if ("b" in op) lists.push(pieces[op.b]!);
      }
    }
    if (indices.length && lists.length) spliceTaskRun(orig, kids, indices, lists, listCtx);
  }

  // Serialise changed pieces left to right, keeping adjacent lists from merging.
  for (let i = 0; i < pieces.length; i++) {
    const p = pieces[i]!;
    if (p.text !== null) continue;
    if (p.recurse) {
      p.text = spliceContainer(p.node, orig.child(p.orig!), p.hintSpan!, {
        ...ctx,
        prefix: childPrefix,
        fileStart: false,
        layout: undefined,
      });
      continue;
    }
    const avoid: string[] = [];
    if (isList(p.node)) {
      for (const n of [pieces[i - 1], pieces[i + 1]]) {
        if (n && isList(n.node) && n.text !== null) {
          const m = listMarkerOf(n.text);
          if (m) avoid.push(m);
        }
      }
    }
    const blockCtx = {
      eol,
      prefix: childPrefix,
      hints: p.hintSpan?.hints,
      aggressive: ctx.aggressive,
      avoidMarkers: avoid,
      atFileStart: ctx.fileStart && i === 0 && pre === "",
    };
    if (ctx.recurse && p.node.type === schema.nodes.table) {
      p.text = restoredSource(ctx.deleted, p.node, childPrefix) ?? null;
      if (p.text === null && p.orig !== null && p.hintSpan) {
        p.text = spliceTable(p.node, orig.child(p.orig), p.hintSpan, blockCtx, ctx);
      }
      if (p.text !== null) continue;
    }
    p.text = isListContainer
      ? serializeListItem(
          p.node,
          itemMarker(orig, span, p.orig, i, ctx),
          blockCtx,
          span.hints?.check,
        )
      : serializeBlock(p.node, blockCtx);
  }
  const changed = pieces.map(
    (p) => p.orig === null || p.text !== source.slice(kids[p.orig]!.from, kids[p.orig]!.to),
  );

  const layout = ctx.layout;
  let out = pre;
  for (let i = 0; i < pieces.length; i++) {
    const p = pieces[i]!;
    const before = out.length;
    if (i > 0) {
      const prev = pieces[i - 1]!;
      const tight =
        isListContainer ||
        ((orig.type === schema.nodes.listItem || orig.type === schema.nodes.taskItem) &&
          isList(p.node));
      const gapAt = (k: number) => source.slice(kids[k - 1]!.to, kids[k]!.from);
      // Pieces standing in for neighbouring original ranges keep the original gap between them.
      const gap = p.gapBefore ?? (prev.hi !== null && p.lo !== null && prev.hi < p.lo ? gapAt(prev.hi + 1) : null);
      if (gap !== null) {
        const blank = /(\r\n|\n|\r)[ \t>]*(\r\n|\n|\r)/.test(gap);
        out +=
          ctx.blankGaps && !tight && !blank && (changed[i] || changed[i - 1])
            ? blankSeparator(childPrefix, eol)
            : gap;
      } else if (isListContainer) {
        out += listGap ?? eol + childPrefix;
      } else if (tight) {
        out += eol + childPrefix;
      } else {
        out += blankSeparator(childPrefix, eol);
      }
    }
    if (layout) {
      const prev = pieces[i - 1];
      layout.seams.push(
        i > 0 &&
          prev!.orig !== null &&
          p.orig === prev!.orig + 1 &&
          out.slice(before) === source.slice(kids[prev!.orig]!.to, kids[p.orig]!.from),
      );
      layout.pieces.push({
        orig: p.orig,
        from: out.length,
        to: out.length + p.text!.length,
        clean: p.orig !== null && !changed[i] && origFps[p.orig] === editFps[i],
      });
    }
    out += p.text!;
  }
  return out + post;
}
