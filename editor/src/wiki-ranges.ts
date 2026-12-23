import type { Root, RootContent } from "mdast";
import type { Handle } from "mdast-util-from-markdown";
import { decodeString } from "micromark-util-decode-string";
import { splitFrontmatter } from "../vendor/lydie-markdown/src/frontmatter";
import { parseWikiTarget } from "../vendor/lydie-markdown/src/parse";
import { parseMdast } from "../vendor/lydie-markdown/src/syntax";
import { escapeImagePercents } from "./image-insertion";

type Link = {
  start: number;
  raw: string;
  target: string;
  kind: "wiki" | "embed" | "markdown";
  angle?: boolean;
};

function pathOnly(value: string): string {
  // Split before percent decoding. A Markdown escape or entity can itself be the separator.
  for (const match of value.matchAll(/\\.|&(?:#\d+|#x[\da-f]+|[a-z\d]+);|[?#]/gi)) {
    const char = decodeString(match[0]);
    if (char === "?" || char === "#") return value.slice(0, match.index);
  }
  return value;
}

// Standalone JavaScriptCore entry point. String offsets match NSString's UTF-16 ranges.
Object.assign(globalThis, {
  wikiRanges(source: string) {
    const offset = splitFrontmatter(source)?.to ?? (source.startsWith("\uFEFF") ? 1 : 0);
    const links: Link[] = [];
    // Only keep destinations whose owner survives parsing (not links inside image alt text).
    const destinations = new WeakMap<object, Link>();
    const destination: Handle = function (token) {
      const owner = this.stack[this.stack.length - 1];
      this.buffer(); // Keep mdast's default exit handler, which resumes this buffer.
      const start = offset + token.start.offset;
      const raw = pathOnly(source.slice(start, offset + token.end.offset));
      const decoded = decodeString(raw);
      const target = owner.type === "image" ? escapeImagePercents(decoded) : decoded;
      if (!target || target.startsWith("//") || /^[a-z][a-z\d+.-]*:/i.test(target)) return;
      destinations.set(owner, { start, raw, target, kind: "markdown", angle: source[start - 1] === "<" });
    };
    const tree = parseMdast(source.slice(offset), undefined, {
      enter: { resourceDestinationString: destination, definitionDestinationString: destination },
    });
    function visit(node: Root | RootContent) {
      const link = destinations.get(node);
      if (link) links.push(link);
      if (node.type === "lydieWikiLink") {
        const { target, heading, blockId } = parseWikiTarget(node.value);
        const raw = target.trim();
        if (!raw) return;
        if (node.embed && /\.(png|jpe?g|gif|webp|svg)$/i.test(raw) &&
            (heading !== null || blockId !== null || target !== raw)) return;
        const start = offset + node.position!.start.offset! + (node.embed ? 3 : 2) + target.indexOf(raw);
        if (!source.startsWith(raw, start)) throw new Error("Unexpected wiki target range");
        links.push({ start, raw, target: raw, kind: node.embed ? "embed" : "wiki" });
      } else if ("children" in node) {
        let codeDepth = 0;
        for (const child of node.children) {
          if (child.type === "html" && (node.type === "paragraph" || node.type === "heading" || node.type === "tableCell")) {
            // Block HTML is already opaque. Inline tags are separate siblings.
            if (/^<code(?:\s|>)/i.test(child.value)) codeDepth++;
            if (/^<\/code\s*>/i.test(child.value)) codeDepth = Math.max(0, codeDepth - 1);
          } else if (!codeDepth) {
            visit(child);
          }
        }
      }
    }
    visit(tree);
    return JSON.stringify(links);
  },
});
