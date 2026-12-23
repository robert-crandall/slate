import { expect, test } from "bun:test";
import { parse } from "../vendor/lydie-markdown/src/index";
import { noteProperties } from "./properties";

test("shows properties in file order without converting scalars or resolving aliases", () => {
  const source = [
    "\uFEFF---", "10: 00019", "2: 2026-12-23", "id: 9007199254740993", "id: 1.00",
    "tags: [first, FALSE, 003]", "list:", "  - apple", "  - pear", "owner: &name Emma",
    "copy: *name", "nested:", "  team: Blue", "  people:", "    - name: Sam",
    "mixed: [alpha, {key: 001}]", "empty:", "tags: []", "...", "body",
  ].join("\r\n");
  expect(noteProperties(parse(source))).toEqual([
    { key: "10", value: "00019" }, { key: "2", value: "2026-12-23" },
    { key: "id", value: "9007199254740993" }, { key: "id", value: "1.00" },
    { key: "tags", value: "first, FALSE, 003" }, { key: "list", value: "apple, pear" },
    { key: "owner", value: "Emma" }, { key: "copy", value: "*name" },
    { key: "nested", value: "team: Blue\r\npeople:\r\n  - name: Sam" },
    { key: "mixed", value: "[alpha, {key: 001}]" }, { key: "empty", value: "" }, { key: "tags", value: "[]" },
  ]);
});

test("shows mappings after comments and across multiple bare CR lines", () => {
  expect(noteProperties(parse("---\r# keep\rtitle: Draft\r---"))).toEqual([
    { key: "title", value: "Draft" },
  ]);
  expect(noteProperties(parse("---\rtitle: Draft\rid: 001\r---"))).toEqual([
    { key: "title", value: "Draft" }, { key: "id", value: "001" },
  ]);
  expect(noteProperties(parse("---\r# keep\rbad: [\r---"))).toBe("# keep\rbad: [\r");
});

test("hides absent and empty mappings and falls back to the original YAML for invalid data", () => {
  for (const source of ["body", "---\n---", "---\n# comment\n---", "---\n{}\n---", "---\nnull\n---", "---\nunclosed"]) {
    expect(noteProperties(parse(source))).toEqual([]);
  }
  for (const yaml of ["bad: [\n", "- item\n", "scalar\n", "unknown: *missing\n"]) {
    expect(noteProperties(parse("---\n" + yaml + "---\nBody"))).toBe(yaml);
  }
});
