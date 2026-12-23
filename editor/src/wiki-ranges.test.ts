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
