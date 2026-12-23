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
    const imageReferences = new Set<string>();
    const linkReferences = new Set<string>();
    const definitions = new Map<Link, string>();
    // Only keep destinations whose owner survives parsing (not links inside image alt text).
    const destinations = new WeakMap<object, Link>();
    const destination: Handle = function (token) {
      const owner = this.stack[this.stack.length - 1];
      this.buffer(); // Keep mdast's default exit handler, which resumes this buffer.
      const start = offset + token.start.offset;
      const raw = pathOnly(source.slice(start, offset + token.end.offset));
      const target = decodeString(raw);
      if (!target || target.startsWith("//") || /^[a-z][a-z\d+.-]*:/i.test(target)) return;
      destinations.set(owner, { start, raw, target, kind: "markdown", angle: source[start - 1] === "<" });
    };
    const tree = parseMdast(source.slice(offset), undefined, {
      enter: { resourceDestinationString: destination, definitionDestinationString: destination },
    });
    function imagePath(link: Link) {
      // The image loader chooses the base folder before it decodes URL escapes.
      link.target = escapeImagePercents(link.target).replace(/^(?=%2f)/i, "./");
    }
    function visit(node: Root | RootContent) {
      if (node.type === "imageReference") imageReferences.add(node.identifier);
      if (node.type === "linkReference") linkReferences.add(node.identifier);
      const link = destinations.get(node);
      if (link) {
        if (node.type === "image") imagePath(link);
        if (node.type === "definition") definitions.set(link, node.identifier);
        links.push(link);
      }
      if (node.type === "lydieWikiLink") {
        const { target, heading, blockId } = parseWikiTarget(node.value);
        const image = node.embed && /\.(png|jpe?g|gif|webp|svg)$/i.test(target.trim());
        const raw = image ? target : target.trim();
        if (!raw) return;
        if (image && (heading !== null || blockId !== null || target !== target.trimEnd())) return;
        const start = offset + node.position!.start.offset! + (node.embed ? 3 : 2) + target.indexOf(raw);
        if (!source.startsWith(raw, start)) throw new Error("Unexpected wiki target range");
        links.push({ start, raw, target: raw, kind: node.embed ? "embed" : "wiki" });
      } else if ("children" in node) {
        // Only paired inline tags delimit examples. A block is already one opaque node.
        const starts: number[] = [];
        const ends = new Map<number, number>();
        node.children.forEach((child, i) => {
          if (child.type !== "html") return;
          if (/^<code(?=\s|>)/i.test(child.value) && !child.value.endsWith("/>")) starts.push(i);
          if (/^<\/code\s*>$/i.test(child.value) && starts.length) ends.set(starts.pop()!, i);
        });
        for (let i = 0; i < node.children.length; i++) {
          const end = ends.get(i);
          if (end !== undefined) i = end;
          else visit(node.children[i]);
        }
      }
    }
    visit(tree);
    for (const [link, id] of definitions) {
      // Shared definitions keep the normal link's navigation semantics.
      if (imageReferences.has(id) && !linkReferences.has(id)) imagePath(link);
    }
    return JSON.stringify(links);
  },
});
