import { extract } from "../vendor/lydie-markdown/src/extract";

// Standalone JavaScriptCore entry point. String offsets match NSString's UTF-16 ranges.
Object.assign(globalThis, {
  wikiRanges(source: string) {
    return JSON.stringify(extract(source).links.flatMap(({ kind, block, from, to, target }) => {
      if (block < 0 || (kind !== "embed" && kind !== "wikilink") || !target.trim()) return [];
      const start = from + (kind === "embed" ? 3 : 2);
      if (!source.startsWith(target, start)) throw new Error("Unexpected wiki target range");
      return [{ from, to, start, target, embed: kind === "embed" }];
    }));
  },
});
