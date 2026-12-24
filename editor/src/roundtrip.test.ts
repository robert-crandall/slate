import { describe, expect, test } from "bun:test";
import { parse, save, extract, normalizeForMarkdown, type DocInput } from "../vendor/lydie-markdown/src/index";
import { parseFragment } from "../vendor/lydie-markdown/src/parse";
import { saveVerifiedInFull } from "../vendor/lydie-markdown/src/save";

describe("vendored @lydie/markdown round-trip guarantees", () => {
  const text = (text: string) => ({ type: "text", text });
  const bold = (value: string) => ({ ...text(value), marks: [{ type: "bold" }] });
  const math = (value: string) => ({ type: "mathInline", content: [text(value)] });
  const br = { type: "hardBreak" };

  function checkSplice(source: string, expected: string, doc: DocInput = parseFragment(expected).doc) {
    const original = parse(source);
    for (const write of [save, saveVerifiedInFull]) {
      const result = write({ original, doc });
      expect(result.source).toBe(expected);
      expect(result.verified).toBe(true);
      const reopened = parseFragment(result.source);
      expect(result.parse.doc.eq(reopened.doc)).toBe(true);
      expect(write({ original: reopened, doc: reopened.doc }).source).toBe(expected);
      expect(write({ original: result.parse, doc }).source).toBe(expected);
      const undo = write({ original: result.parse, doc: original.doc });
      expect(undo.source).toBe(source);
      expect(undo.verified).toBe(true);
    }
  }

  test.each([
    "&#32;\n\nA\n\nB",
    "B\n\nA  \n\n&#32;\n\n## Keep  \n",
    "A  \r\n\r\n&#9;\r\n\r\nB\r\n\r\n* Keep  \r\n",
    "&#10;\n\nA\n\nB\n\n**&#32;**\n",
    "> * start\n>\n>   &#32;\n>\n>   A  \n>\n>   B\n",
  ])("keeps collapsed paragraphs and their neighbors in %j", source => {
    checkSplice(source, source.replace("B", "Edited"));
  });

  test.each([
    ["> &#32;\n>\n> # Head\n> text", "> &#32;\n>\n> Head\n>\n> text"],
    ["> &#x20;\r\n>\r\n> # Head\r\n> text", "> &#x20;\r\n>\r\n> Head\r\n>\r\n> text"],
  ])("removing a quoted heading keeps paragraphs separate in %j", (source, expected) => {
    checkSplice(source, expected);
  });

  test.each(["**&#32;**", "&#x20;"])("editing a mixed checkbox keeps %s verbatim", space => {
    const source = `- [x] one\n\n  ${space}\n- plain`;
    checkSplice(source, source.replace("one", "two"));
  });

  test("rewriting an ordered list keeps a marked space instead of literal delimiters", () => {
    checkSplice("1. one\n\n   **&#32;**", "2. one\n\n   **&#32;**");
  });

  test("disposable paragraphs do not move a source space across an edit", () => {
    const content = [" ", "A!", " ", "B", ""].map(value => ({
      type: "paragraph", content: value ? [text(value)] : [],
    }));
    checkSplice("A\n\n&#32;\n\nB", "A!\n\n&#32;\n\nB", { type: "doc", content });
  });

  test("a no-op save keeps source spaces without changing public normalization", () => {
    const original = parse("&#32;\n\nA\n\nB");
    expect(original.doc.firstChild!.textContent).toBe(" ");
    expect(normalizeForMarkdown(original.doc).eq(parse("A\n\nB").doc)).toBe(true);
    expect(save({ original, doc: original.doc }).source).toBe(original.source);
  });

  test("duplicating a space paragraph does not give the copy a source span", () => {
    const original = parse("&#32;\n\nA\n\nB");
    const { content, firstChild } = original.doc;
    const doc = original.doc.copy(content.append(content.cut(0, firstChild!.nodeSize)));
    expect(save({ original, doc }).source).toBe(original.source);
  });

  test("an incomplete source map falls back to the entire edited document", () => {
    const parsed = parse("A\n\nB\n\nC");
    const original = { ...parsed, body: { ...parsed.body, children: parsed.body.children!.slice(1) } };
    const doc = parse("Edited\n\nB\n\nC").doc;
    const result = save({ original, doc });
    expect(result.source).toBe("Edited\n\nB\n\nC\n");
    expect(result.verified).toBe(true);
  });

  test.each([
    { name: "closing punctuation", content: [bold(","), text("ox")], markdown: "**,**&#111;x" },
    { name: "both flanks", content: [text("a"), bold("。"), text("𐐀x")], markdown: "&#97;**。**&#66560;x" },
    { name: "opening punctuation", content: [text("a𐐀"), bold("!")], markdown: "a&#66560;**!**" },
    { name: "valid flanks", content: [text("("), bold(","), text(") ox")], markdown: "(**,**) ox" },
    { name: "shared flank", content: [bold(","), text("x"), bold("!")], markdown: "**,**&#120;**!**" },
    { name: "literal backslash", content: [text("\\t"), bold(",")], markdown: "\\\\&#116;**,**" },
    {
      name: "adjacent emphasis",
      content: [{ ...text("one"), marks: [{ type: "italic" }] }, bold(","), text("two")],
      markdown: "*one*__,__&#116;wo",
    },
    {
      name: "linked URL before punctuation",
      content: [parse("https://example.com").doc.firstChild!.firstChild!.toJSON(), bold("!")],
      markdown: "<https://example.com>**!**",
    },
    {
      name: "marked leading break", original: "**old  \nnext**",
      content: [{ ...br, marks: bold("x").marks }, bold("next")], markdown: "**\\\nnext**",
    },
    {
      name: "formula beside emphasis", content: [math("$1"), bold("/kg")],
      markdown: "\\$&#49;**/kg**", reopened: [text("$1"), bold("/kg")],
    },
    { name: "escaped TeX", content: [math("\\$1")], markdown: "$\\$1$" },
    { name: "literal fallback", content: [math("$1")], markdown: "\\$1", reopened: [text("$1")] },
    {
      name: "identical bytes after a failed save", content: [{ type: "rawInline", attrs: { source: "plain" } }],
      markdown: "plain", reopened: [text("plain")],
    },
    {
      name: "space-only link",
      content: [{ ...text(" "), marks: [{ type: "link", attrs: { href: "dest", title: null, angle: false } }] }],
      markdown: "[ ](dest)",
    },
    { name: "leading break", content: [br, text("next")], markdown: "\\\nnext" },
    {
      name: "leading break with two-space hint",
      original: "old  \nline", content: [br, text("next"), br, text("line")], markdown: "\\\nnext  \nline",
    },
  ])("round-trips $name without rewriting neighbors", ({ original, content, markdown, reopened }) => {
    const note = (line: string) => "## Keep  \n\n" + line + "\n\n* untouched  \n";
    const parsed = parse(note(original ?? "old"));
    const doc = parsed.doc.toJSON();
    doc.content[1].content = content;
    const result = save({ original: parsed, doc });
    expect(result.source).toBe(note(markdown));
    expect(result.verified).toBe(!reopened);
    const read = parse(result.source);
    expect(read.doc.child(1).toJSON()).toEqual({ type: "paragraph", content: reopened ?? content });
    const again = save({ original: result.parse, doc });
    expect(again.source).toBe(result.source);
    expect(again.verified).toBe(result.verified);
    expect(save({ original: read, doc: read.doc }).source).toBe(result.source);
  });

  test("deleting both bold words leaves just the visible break, not empty markers", () => {
    const original = parse("**old  \nold**next\n");
    const doc = original.doc.toJSON();
    const content = doc.content[0].content;
    doc.content[0].content = [content[1], content[3]];
    const result = save({ original, doc });
    expect(result.source).toBe("\\\nnext\n");
    expect(parse(result.source).doc.firstChild!.toJSON().content).toEqual([br, text("next")]);
    expect(save({ original: result.parse, doc }).source).toBe(result.source);
  });

  test.each([
    ["old  \nnext", "\\\nnext"],
    ["**old  \nnext**", "**\\\nnext**"],
  ])("undo keeps ordinary two-space breaks after %s", (before, after) => {
    const original = parse(before + "  \ntail\n");
    const doc = original.doc.toJSON();
    doc.content[0].content.shift();
    const result = save({ original, doc });
    expect(result.source).toBe(after + "  \ntail\n");
    expect(save({ original: result.parse, doc: original.doc }).source).toBe(original.source);
  });

  test.each([
    "*one***two**🙂", "*one,***!two**🙂", "*Sale:***$5**<https://example.com>",
  ])("keeps adjacent marks in %s", prefix => {
    const original = parse(prefix + " ok\n");
    const doc = original.doc.toJSON();
    const last = doc.content[0].content.at(-1);
    last.text = last.text.replace("ok", "yes");
    const result = save({ original, doc });
    expect(parse(result.source).doc.toJSON()).toEqual(doc);
  });

  test("doesn't turn a non-round-tripping character reference into a replacement character", () => {
    const original = parse("old");
    const doc = original.doc.toJSON();
    doc.content[0].content = [bold(","), text("\u0080x")];
    expect(save({ original, doc }).source).toContain("\u0080x");
  });

  test("a leading break in a single-line heading doesn't add a literal backslash", () => {
    const original = parse("### old\n");
    const doc = original.doc.toJSON();
    doc.content[0].content = [{ ...br, marks: bold("x").marks }, bold("next")];
    const result = save({ original, doc });
    expect(result.source).toBe("### **next**\n");
    expect(result.verified).toBe(false);
    expect(parse(result.source).doc.textContent).toBe("next");
    expect(save({ original: result.parse, doc }).source).toBe(result.source);
  });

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
