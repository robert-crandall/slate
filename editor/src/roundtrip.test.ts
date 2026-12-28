import { describe, expect, test } from "bun:test";
import { parse, save, extract } from "../vendor/lydie-markdown/src/index";
import { parseFragment } from "../vendor/lydie-markdown/src/parse";

describe("vendored @lydie/markdown round-trip guarantees", () => {
  const text = (text: string) => ({ type: "text", text });
  const bold = (value: string) => ({ ...text(value), marks: [{ type: "bold" }] });
  const math = (value: string) => ({ type: "mathInline", content: [text(value)] });
  const br = { type: "hardBreak" };

  test("clearing parent, nested and sibling task labels keeps every checkbox in place", () => {
    const original = parse("- [ ] first\n  - [x] keep\n  - [ ] child\n    - [x] deep\n- [X] done\n- [ ] last\n");
    const doc = original.doc.toJSON();
    const [first, middle, last] = doc.content[0].content;
    const child = first.content[1].content[1];
    for (const item of [first, child, child.content[1].content[0], middle, last]) {
      item.content[0] = { type: "paragraph" };
    }
    const result = save({ original, doc });
    expect(result.verified).toBe(true);
    expect(result.source).toBe("- [ ] \n  - [x] keep\n  - [ ] \n    - [x] \n- [X] \n- [ ] \n");
    expect(parse(result.source).doc.toJSON()).toEqual(doc);
    expect(save({ original: result.parse, doc }).source).toBe(result.source);
  });

  test.each(["-", "*", "+"])("bare %s tasks can be toggled and filled without rewriting neighbors", marker => {
    const source = marker + " [ ]\r\n  *  child  \r\n" + marker + " [x]\r\n";
    const original = parse(source);
    const doc = original.doc.toJSON();
    const [parent, sibling] = doc.content[0].content;
    expect(parent).toMatchObject({ type: "taskItem", attrs: { checked: false } });
    expect(sibling).toMatchObject({ type: "taskItem", attrs: { checked: true } });
    expect(save({ original, doc }).source).toBe(source);
    parent.attrs = { ...parent.attrs, checked: true };
    const toggled = save({ original, doc });
    expect(toggled.source).toBe(source.replace("[ ]", "[x] "));
    expect(toggled.verified).toBe(true);
    sibling.content[0].content = [text("done")];
    const filled = save({ original: toggled.parse, doc });
    expect(filled.source).toBe(toggled.source.replace("[x]\r\n", "[x] done\r\n"));
    expect(filled.verified).toBe(true);
    expect(parse(filled.source).doc.toJSON()).toEqual(doc);
  });

  test.each(["[[Buy]]", "**bold**"])("a bare task filled with %s can still be toggled after saving", label => {
    const original = parse("- [ ]");
    const doc = original.doc.toJSON();
    const item = doc.content[0].content[0];
    item.content[0] = parse(label).doc.firstChild!.toJSON();
    const filled = save({ original, doc });
    expect(filled.source).toBe("- [ ] " + label);
    expect(filled.verified).toBe(true);
    item.attrs = { ...item.attrs, checked: true };
    const toggled = save({ original: filled.parse, doc });
    expect(toggled.source).toBe("- [x] " + label);
    expect(toggled.verified).toBe(true);
    expect(parse(toggled.source).doc.toJSON()).toEqual(doc);
  });

  test("clearing a tab-separated task leaves its empty parent untouched", () => {
    const original = parse("- [ ] \t\n  - [ ]\tBuy");
    const doc = original.doc.toJSON();
    const parent = doc.content[0].content[0];
    parent.content[1].content[0].content[0] = { type: "paragraph" };
    const result = save({ original, doc });
    expect(result.source).toBe("- [ ] \t\n  - [ ] ");
    expect(result.verified).toBe(true);
  });

  test.each([
    ["- [ ]\n- [ ] milk\n\n[x]: /guide", "- [x] \n- [ ] milk\n\n[x]: /guide"],
    ["- [ ]\t", "- [x] "],
    ["- [ ] \t", "- [x] "],
    ["- [ ] Email a&#64;example.org", "- [x] Email a&#64;example.org"],
  ])("toggling a task preserves the label and reopens as checked: %s", (source, expected) => {
    const original = parse(source);
    const doc = original.doc.toJSON();
    const item = doc.content[0].content[0];
    item.attrs = { ...item.attrs, checked: true };
    const toggled = save({ original, doc });
    expect(toggled.source).toBe(expected);
    expect(toggled.verified).toBe(true);
    expect(parse(toggled.source).doc.toJSON()).toEqual(doc);
  });

  test.each([
    ["todo", "*  __two__\n* todo\n* [ ] \n\nold\n"],
    ["a", "*  __two__\n* [ ] \n\nold\n"],
  ])("an unverifiable formula keeps the literal checkbox beside task %s", (label, original) => {
    const doc = parse("* __two__\n- [ ] " + label + "\n* \\[ ]\n\nold\n").doc.toJSON();
    doc.content[3].content = [math("$1")];
    const saved = save({ original, doc });
    expect(saved.verified).toBe(false);
    expect(saved.source).toBe("*  __two__\n\n- [ ] " + label + "\n\n* \\[ ]\n\n\\$1\n");
    doc.content[3].content = [text("$1")];
    expect(parse(saved.source).doc.toJSON()).toEqual(doc);
  });

  test.each(["[ ]", "[x]", "[X]"])("a new bullet containing only %s stays literal", box => {
    const doc = parse("- plain").doc.toJSON();
    doc.content[0].content[0].content[0].content = [text(box)];
    const result = save({ original: "", doc });
    expect(result.source).toBe("- \\" + box + "\n");
    expect(result.verified).toBe(true);
    const reopened = parse(result.source);
    expect(reopened.doc.toJSON()).toEqual(doc);
    expect(save({ original: reopened, doc }).source).toBe(result.source);
  });

  test.each(["[ ]", "[x]"])("escaped %s and code stay literal", box => {
    const source = "- \\" + box + "\n\n* `" + box + "`\n\n```\n- " + box + "\n```";
    const original = parse(source);
    const [escaped, inline, fence] = original.doc.children;
    expect(escaped.type.name).toBe("bulletList");
    expect(escaped.textContent).toBe(box);
    expect(inline.type.name).toBe("bulletList");
    expect(inline.textContent).toBe(box);
    expect(fence.type.name).toBe("codeBlock");
    expect(fence.textContent).toBe("- " + box);
    expect(save({ original, doc: original.doc }).source).toBe(source);
  });

  test("a resolved shortcut reference is not an empty task", () => {
    const original = parse("- [x]\n\n[x]: /guide");
    expect(original.doc.firstChild!.type.name).toBe("bulletList");
    expect(original.doc.firstChild!.firstChild!.firstChild!.firstChild!.attrs.source).toBe("[x]");
  });

  test.each([
    ["&#32;\n\nA\n\nB", "A\n\nEdited"],
    ["A  \r\n\r\n&#32;\r\n\r\nB", "A  \r\n\r\nEdited"],
  ])("keeps visible paragraphs in order after editing %s", (source, expected) => {
    const original = parse(source);
    const doc = original.doc.toJSON();
    expect(save({ original, doc }).source).toBe(source);
    doc.content.at(-1).content = [text("Edited")];
    const result = save({ original, doc });
    expect(result.source).toBe(expected);
    expect(result.verified).toBe(true);
    expect(parse(result.source).doc.children.map(p => p.textContent)).toEqual(["A", "Edited"]);
    expect(save({ original: result.parse, doc }).source).toBe(expected);
  });

  test("converting a heading after an empty block keeps the following paragraph separate", () => {
    const original = parse("&#32;\r\n# A\r\n\r\nB");
    const doc = original.doc.toJSON();
    expect(save({ original, doc }).source).toBe(original.source);
    doc.content[1] = { type: "paragraph", content: [text("A")] };
    const result = save({ original, doc });
    expect(parse(result.source).doc.children.map(p => p.textContent)).toEqual(["A", "B"]);
    expect(result.verified).toBe(true);
  });

  test("editing past an empty block keeps a paragraph from becoming a link title", () => {
    const original = parse("[a]: /u\n&#32;\n\n(see below)\n\nC");
    const doc = original.doc.toJSON();
    expect(save({ original, doc }).source).toBe(original.source);
    doc.content.at(-1).content = [text("Edited")];
    const result = save({ original, doc });
    expect(parse(result.source).doc.children.map(p => p.textContent)).toEqual(["", "(see below)", "Edited"]);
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

  test("reference headings expose visible labels without rewriting their Markdown", () => {
    const source = [
      "## [_Setup_][guide] [**Bold**][] [~~Gone~~] [==Mark==][guide] [`_code_`][guide]",
      "## [Missing][unknown] [Literal][] [Shortcut]",
      "## ![_Badge_][guide] Roadmap",
      "before",
      "[guide]: https://example.org",
      "[**Bold**]: other.md",
      "[~~Gone~~]: other.md",
    ].join("\r\n\r\n") + "\r\n";
    const original = parse(source);
    expect(extract(source).headings.map(h => h.text)).toEqual([
      "Setup Bold Gone Mark _code_",
      "[Missing][unknown] [Literal][] [Shortcut]",
      "Badge Roadmap",
    ]);
    const doc = original.doc.toJSON();
    doc.content[3].content = [text("after")];
    const result = save({ original, doc });
    expect(result.verified).toBe(true);
    expect(result.source).toBe(source.replace("before", "after"));
  });

  test("reference headings use wiki aliases and keep code literal outside tables", () => {
    const source = [
      "## [See [[Plan|Next]]][guide] [`a\\|b`][guide]",
      "| Col |\n| --- |\n| [`a\\|b`][guide] |",
      "[guide]: https://example.org",
    ].join("\n\n");
    expect(extract(source).headings[0]?.text).toBe("See Next a\\|b");
  });

  test("reference headings keep literal angle brackets and distinguish code from line breaks", () => {
    const source = [
      "## ![Use `<kbd>` &lt;Badge&gt; <i>now</i>][ref]",
      "[First  \nSecond `a\nb`][ref]\n---",
      "[ref]: other.md",
    ].join("\n\n");
    expect(extract(source).headings.map(h => h.text)).toEqual(["Use <kbd> <Badge> now", "First\nSecond a b"]);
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
