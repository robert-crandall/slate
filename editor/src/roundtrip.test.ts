import { describe, expect, test } from "bun:test";
import { parse, save, extract } from "../vendor/lydie-markdown/src/index";

describe("vendored @lydie/markdown round-trip guarantees", () => {
  test("preserves untouched lines byte-for-byte and never injects YAML frontmatter", () => {
    const original = [
      "# Project Notes",
      "",
      "* Custom star bullet untouched",
      "* Another untouched line with [[Wiki Link]]",
      "",
      "## Checklist",
      "",
      "- [ ] First task",
      "- [x] Done task",
      "",
      "> [!NOTE]",
      "> Markdown alert stays intact.",
      "",
    ].join("\n");

    const parsed = parse(original);
    const json = parsed.doc.toJSON();
    // Edit only the first heading text
    json.content[0].content[0].text = "Updated Project Notes";

    const result = save({ original: parsed, doc: json });
    expect(result.verified).toBe(true);
    expect(result.source.startsWith("---")).toBe(false);
    expect(result.source).toContain("# Updated Project Notes");
    expect(result.source).toContain("* Custom star bullet untouched");
    expect(result.source).toContain("* Another untouched line with [[Wiki Link]]");
    expect(result.source).toContain("> [!NOTE]\n> Markdown alert stays intact.");
  });

  test("editing a list item that starts with an embed keeps the list intact", () => {
    const source = "1. ![[step1.png|300]]\n\n   Click Save\n";
    const original = parse(source);
    const doc = original.doc.toJSON();
    doc.content[0].content[0].content[1].content[0].text += "!";
    const result = save({ original, doc });
    expect(result.verified).toBe(true);
    expect(result.source).toBe(source.replace("Save", "Save!"));
  });

  test("moving a list with a sized embed into a header preserves both table columns", () => {
    const original = parse("| Left | Right |\n| --- | --- |\n| ok | hi |\n");
    const doc = original.doc.toJSON();
    doc.content[0].content[0].content[0].content = parse("- First\n- Next ![[photo.png|300]]\n").doc.toJSON().content;
    const result = save({ original, doc });
    expect(result.verified).toBe(true);
    expect(result.source).toContain("![[photo.png\\|300]]");
    expect(result.parse.doc.firstChild?.firstChild?.childCount).toBe(2);
  });

  test("moving a standalone embed into a table cell keeps its source", () => {
    const original = parse("| Left | Right |\n| --- | --- |\n| ok | hi |\n");
    const doc = original.doc.toJSON();
    doc.content[0].content[1].content[0].content = parse("![[photo.png|300]]").doc.toJSON().content;
    const result = save({ original, doc });
    expect(result.verified).toBe(true);
    expect(result.source).toContain("| ![[photo.png\\|300]] | hi |");
  });

  test("extracts headings and wikilinks for the Inspector", () => {
    const md = "# Main\n\nSee [[Projects/Roadmap]] and [[Recipes/Chili|Chili]].\n\n## Details\n\nBody.\n";
    const info = extract(md);

    expect(info.headings.map((h) => ({ level: h.level, text: h.text }))).toEqual([
      { level: 1, text: "Main" },
      { level: 2, text: "Details" },
    ]);
    expect(info.links.map((l) => l.target)).toContain("Projects/Roadmap");
    expect(info.links.map((l) => l.target)).toContain("Recipes/Chili");
  });
});
