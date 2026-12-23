import { describe, expect, test } from "bun:test";
import { parse, save, extract } from "../vendor/lydie-markdown/src/index";
import { parseFragment } from "../vendor/lydie-markdown/src/parse";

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

  test.each(["", "\uFEFF"])("keeps pasted YAML between rules in the body (BOM: %j)", (bom) => {
    const original = parse(bom + "---\n\nreplace\n");
    const doc = parseFragment("---\n\ntitle: inserted\n\n---\n").doc;
    const result = save({ original, doc });

    expect(result.source).toBe(bom + "***\n\ntitle: inserted\n\n---\n");
    expect(result.verified).toBe(true);
    expect(result.parse.frontmatter).toBeNull();
    expect(result.parse.doc.eq(doc)).toBe(true);
  });

  test("keeps rules out of frontmatter even when another block cannot round-trip", () => {
    const original = parse("---\n\nreplace\n");
    const doc = parseFragment("---\n\ntitle: inserted\n\n---\n").doc.toJSON();
    doc.content.push({ type: "rawBlock", attrs: { source: "ordinary paragraph" } });
    const result = save({ original, doc });

    expect(result.verified).toBe(false);
    expect(result.parse.frontmatter).toBeNull();
    expect(result.source).toBe("***\n\ntitle: inserted\n\n---\n\nordinary paragraph\n");
  });

  test("preserves a lone opening rule verbatim when editing the next paragraph", () => {
    const original = parse("---  \r\n\r\nreplace\r\n");
    const doc = parseFragment("---\n\nchanged\n").doc;
    expect(save({ original, doc }).source).toBe("---  \r\n\r\nchanged\r\n");
  });

  test("preserves existing frontmatter and the rules below it verbatim", () => {
    const head = "---\ntitle: original # keep\n---\n";
    const body = "---\n\ntitle: inserted\n\n---\n";
    const original = parse(head + "---\n\nreplace\n");
    const result = save({ original, doc: parseFragment(body).doc });

    expect(result.verified).toBe(true);
    expect(result.source).toBe(head + body);
    expect(result.parse.properties).toEqual({ title: "original" });
  });

  test.each(["\n", "\r\n", "\r"])("separates the first paragraph from a final YAML fence (%j)", eol => {
    for (const fence of ["---", "...  "]) {
      const head = ["\uFEFF---", "id: 001 # keep", fence].join(eol);
      const original = parse(head);
      expect(save({ original, doc: original.doc }).source).toBe(head);
      const result = save({ original, doc: parse("Hello").doc });
      expect(result.source).toBe(head + eol + "Hello" + eol);
      expect(result.verified).toBe(true);
      expect(result.parse.doc.textContent).toBe("Hello");
    }
  });

  test("preserves a recursive YAML alias across the first and subsequent body edits", () => {
    const head = "---\nrefs: &r [*r]\n---";
    let original = parse(head);
    for (const text of ["Hello", "Hello again"]) {
      const result = save({ original, doc: parse(text).doc });
      expect(result.verified).toBe(true);
      expect(result.source).toBe(head + "\n" + text + "\n");
      expect(result.parse.doc.textContent).toBe(text);
      original = result.parse;
    }
  });

  test("edits one property without rewriting bare CR lines or comments", () => {
    const source = "---\r# keep\rtitle: Draft\rid: 001\r---\rBody";
    const original = parse(source);
    const properties = { title: "Published", id: 1 };
    const result = save({ original, doc: original.doc, properties });
    expect(result.verified).toBe(true);
    expect(result.source).toBe(source.replace("Draft", "Published"));
    expect(result.parse.properties).toEqual(properties);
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

  test("editing trailing prose keeps adjacent bold, italic and code intact", () => {
    const original = parse("**Status:**_open_`P1` today\n");
    const doc = original.doc.toJSON();
    doc.content[0].content.at(-1).text = " tomorrow";
    const result = save({ original, doc });
    expect(result.verified).toBe(true);
    expect(result.source).toBe("**Status:**_open_`P1` tomorrow\n");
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
