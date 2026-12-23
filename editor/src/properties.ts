import { isMap, isScalar, isSeq, parseDocument, type Node } from "yaml";
import { yamlForParsing } from "../vendor/lydie-markdown/src/frontmatter";
import type { ParseResult } from "../vendor/lydie-markdown/src/index";

type Property = { key: string; value: string };

export function noteProperties({ source, frontmatter }: ParseResult): Property[] | string {
  if (!frontmatter) return [];
  const raw = source.slice(frontmatter.yamlFrom, frontmatter.yamlTo);
  if (frontmatter.error) return raw;
  const yaml = yamlForParsing(raw);
  const { contents } = parseDocument(yaml, { uniqueKeys: false });
  if (!contents) return [];
  if (!isMap(contents)) return raw;

  // Use source ranges, not JS values: numeric keys can reorder and scalars can lose precision.
  function spelling(node: Node | null) {
    if (!node?.range) return "";
    const [start, end] = node.range;
    const text = yaml.slice(start, end).replace(/\r?\n$/, "");
    if (isScalar(node) || !text.includes("\n")) return text;
    const indent = yaml.slice(yaml.lastIndexOf("\n", start - 1) + 1, start);
    return indent.trim() ? text : text.replaceAll("\n" + indent, "\n");
  }

  return contents.items.map(({ key, value }) => ({
    key: spelling(key),
    value: isSeq(value) && value.items.length > 0 && value.items.every(isScalar)
      ? value.items.map(spelling).join(", ")
      : spelling(value),
  }));
}

export function renderProperties(panel: HTMLDetailsElement, parsed: ParseResult) {
  const properties = noteProperties(parsed);
  const rows = panel.querySelector("dl")!;
  const raw = panel.querySelector("pre")!;
  const count = panel.querySelector("summary span")!;
  panel.hidden = properties.length === 0;
  rows.replaceChildren();
  const invalid = typeof properties === "string";
  rows.hidden = invalid;
  raw.hidden = !invalid;
  raw.textContent = invalid ? yamlForParsing(properties) : "";
  count.textContent = invalid ? "Raw YAML" : `(${properties.length})`;
  if (invalid) return;
  for (const { key, value } of properties) {
    const term = document.createElement("dt");
    const description = document.createElement("dd");
    term.textContent = key;
    description.textContent = value;
    rows.append(term, description);
  }
}
