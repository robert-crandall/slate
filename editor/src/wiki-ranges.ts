import type { Root, RootContent } from "mdast";
import type { Handle } from "mdast-util-from-markdown";
import { decodeString } from "micromark-util-decode-string";
import { splitFrontmatter } from "../vendor/lydie-markdown/src/frontmatter";
import { parseWikiTarget } from "../vendor/lydie-markdown/src/parse";
import { parseMdast } from "../vendor/lydie-markdown/src/syntax";

type Link = {
  start: number;
  raw: string;
  target: string;
  kind: "wiki" | "embed" | "markdown";
  angle?: boolean;
};

// Standalone JavaScriptCore entry point. String offsets match NSString's UTF-16 ranges.
Object.assign(globalThis, {
  wikiRanges(source: string) {
    const offset = splitFrontmatter(source)?.to ?? (source.startsWith("\uFEFF") ? 1 : 0);
    const links: Link[] = [];
    const destination: Handle = function (token) {
      this.buffer(); // Keep mdast's default exit handler, which resumes this buffer.
      const start = offset + token.start.offset;
      const value = source.slice(start, offset + token.end.offset);
      const decoded = decodeString(value);
      const target = decoded.split(/[?#]/, 1)[0];
      if (!target || target.startsWith("//") || /^[a-z][a-z\d+.-]*:/i.test(target)) return;
      // A literal # inside a numeric entity is not a fragment delimiter.
      const end = target.length === decoded.length ? value.length : value.indexOf(decoded[target.length], target.length);
      const raw = value.slice(0, end);
      if (end < 0 || decodeString(raw) !== target) return;
      links.push({ start, raw, target, kind: "markdown", angle: source[start - 1] === "<" });
    };
    const tree = parseMdast(source.slice(offset), undefined, {
      enter: { resourceDestinationString: destination, definitionDestinationString: destination },
    });
    function visit(node: Root | RootContent) {
      if (node.type === "lydieWikiLink") {
        const { target } = parseWikiTarget(node.value);
        const raw = target.trim();
        if (!raw) return;
        const start = offset + node.position!.start.offset! + (node.embed ? 3 : 2) + target.indexOf(raw);
        if (!source.startsWith(raw, start)) throw new Error("Unexpected wiki target range");
        links.push({ start, raw, target: raw, kind: node.embed ? "embed" : "wiki" });
      } else if ("children" in node) {
        node.children.forEach(visit);
      }
    }
    visit(tree);
    return JSON.stringify(links);
  },
});
