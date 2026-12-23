import { expect, test } from "bun:test";
import "./wiki-ranges";

function paths(source: string) {
  const bridge = globalThis as typeof globalThis & { wikiRanges(source: string): string };
  const links: { start: number; raw: string; target: string }[] = JSON.parse(bridge.wikiRanges(source));
  return links.sort((a, b) => a.start - b.start).map(({ start, raw, target }) =>
    [source.slice(start, start + raw.length), target]);
}

test("keeps the raw suffix outside the path even when Markdown escapes change its length", () => {
  expect(paths([
    "[a](B.md\\#here) [b](B.md&#35;here) [c](A&#32;B&#32;C.md#here)",
    "", "> [d]: <Folder/A%23B.md&quest;x#here> 'keep me'",
  ].join("\r\n"))).toEqual([
    ["B.md", "B.md"], ["B.md", "B.md"], ["A&#32;B&#32;C.md", "A B C.md"],
    ["Folder/A%23B.md", "Folder/A%23B.md"],
  ]);
});

test("only returns editable destinations, not code, alt text, or unsupported image embeds", () => {
  expect(paths([
    "<code>[example](a.md)</code> <img src='a.png'> ![[a.png#section]] ![[ a.png |300]]",
    "![see [example](a.md)](photo.png) [![alt](chart.png)](b.md)",
    "[`x](fake.md)`](real.md) ![[note#section]]",
  ].join("\n"))).toEqual([
    ["photo.png", "photo.png"], ["chart.png", "chart.png"], ["b.md", "b.md"],
    ["real.md", "real.md"], ["note", "note"],
  ]);
});

test("ends HTML code at the matching closing tag and decodes image URLs like the editor", () => {
  expect(paths([
    "<code>\nexample\n</code>", "", "[after](Old.md) [[Old]]",
    'before <code><code>x</code>[example](Old.md)</code> **<code title="a>b">[demo](Old.md)</code>**',
    "![x](My%20Folder/100%.svg) [note](My%20Folder/100%.md)",
    "![x][ref] ![[ photo.png]] ![](%2Fpic.png)", "", "[ref]: My%20Folder/100%.svg",
    "", "Use the <code> tag. See [[Next]]",
    "", "<code>![demo][unused]</code>", "", "[unused]: My%20Folder/100%.md",
  ].join("\n"))).toEqual([
    ["Old.md", "Old.md"], ["Old", "Old"],
    ["My%20Folder/100%.svg", "My%20Folder/100%25.svg"],
    ["My%20Folder/100%.md", "My%20Folder/100%.md"],
    [" photo.png", " photo.png"], ["%2Fpic.png", "./%2Fpic.png"],
    ["My%20Folder/100%.svg", "My%20Folder/100%25.svg"], ["Next", "Next"],
    ["My%20Folder/100%.md", "My%20Folder/100%.md"],
  ]);
});
