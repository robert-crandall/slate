import type { Node } from "@tiptap/pm/model";
import { Plugin, PluginKey } from "@tiptap/pm/state";
import { AttrStep } from "@tiptap/pm/transform";
import { Decoration, DecorationSet, type EditorView } from "@tiptap/pm/view";
import { decodeString } from "micromark-util-decode-string";
import { refractor, type Syntax } from "refractor/core";
import bash from "refractor/bash";
import c from "refractor/c";
import cpp from "refractor/cpp";
import csharp from "refractor/csharp";
import css from "refractor/css";
import diff from "refractor/diff";
import docker from "refractor/docker";
import go from "refractor/go";
import hcl from "refractor/hcl";
import java from "refractor/java";
import javascript from "refractor/javascript";
import json from "refractor/json";
import jsx from "refractor/jsx";
import kotlin from "refractor/kotlin";
import markdown from "refractor/markdown";
import markup from "refractor/markup";
import php from "refractor/php";
import python from "refractor/python";
import ruby from "refractor/ruby";
import rust from "refractor/rust";
import sql from "refractor/sql";
import swift from "refractor/swift";
import toml from "refractor/toml";
import tsx from "refractor/tsx";
import typescript from "refractor/typescript";
import yaml from "refractor/yaml";

function language(label: string, syntax: Syntax, tag = syntax.displayName, ...aliases: string[]) {
  refractor.register(syntax);
  const grammar = syntax.displayName;
  return { label, tag, grammar, aliases: [tag, grammar, ...(syntax.aliases ?? []), ...aliases] };
}

export const languages = [
  language("Bash / Shell", bash, "bash", "zsh"),
  language("C", c),
  language("C++", cpp, "cpp", "c++"),
  language("C#", csharp, "csharp", "c#"),
  language("CSS", css),
  language("Diff", diff, "diff", "patch"),
  language("Dockerfile", docker, "dockerfile"),
  language("Go", go, "go", "golang"),
  language("HTML", markup, "html"),
  language("Java", java),
  language("JavaScript", javascript, "javascript", "mjs", "cjs"),
  language("JSON", json),
  language("JSX", jsx, "jsx", "javascriptreact"),
  language("Kotlin", kotlin),
  language("Markdown", markdown),
  language("PHP", php),
  language("Python", python, "python", "python3"),
  language("Ruby", ruby),
  language("Rust", rust, "rust", "rs"),
  language("SQL", sql),
  language("Swift", swift),
  language("Terraform / HCL", hcl, "terraform", "tf"),
  language("TOML", toml),
  language("TypeScript", typescript),
  language("TSX", tsx, "tsx", "typescriptreact"),
  language("YAML", yaml),
];

export function codeTag(info: string | null) {
  const raw = info?.match(/[^ \t]+/)?.[0] ?? "";
  const tag = decodeString(raw);
  return /\s/.test(tag) ? raw : tag;
}

export function languageFor(info: string | null) {
  const tag = codeTag(info).toLowerCase();
  return languages.find(language => language.aliases.includes(tag));
}

const styles = new Map<string, string>();
for (const [style, types] of Object.entries({
  comment: "comment prolog doctype cdata",
  keyword: "keyword atrule important bold deleted tag",
  string: "string char attr-value regex inserted selector",
  value: "number boolean constant symbol builtin property variable attr-name",
  function: "function class-name title url italic",
  operator: "operator punctuation",
})) {
  for (const type of types.split(" ")) styles.set(type, "syntax-" + style);
}

interface Token {
  from: number;
  to: number;
  style: string;
}

function tokens(node: Node): Token[] {
  const language = languageFor(node.attrs.language);
  if (!language || !node.content.size || node.content.size > 16_000) return [];
  const source = node.textContent;
  const ranges: Token[] = [];
  let offset = 0;
  function visit(children: ReturnType<typeof refractor.highlight>["children"], style?: string) {
    for (const child of children) {
      if (child.type === "text") {
        const to = offset + child.value.length;
        if (style && to > offset) ranges.push({ from: offset, to, style });
        offset = to;
      } else if (child.type === "element") {
        const classes = child.properties.className;
        const color = Array.isArray(classes) && classes.map(name => styles.get(String(name))).find(Boolean);
        visit(child.children, color || style);
      }
    }
  }
  try {
    visit(refractor.highlight(source, language.grammar).children);
  } catch (error) {
    console.warn("Could not highlight code block", error);
    return [];
  }
  return offset === source.length && ranges.length <= 2_000 ? ranges : [];
}

export const syntaxKey = new PluginKey<DecorationSet>("codeSyntax");

export function refreshCodeSyntax(view: EditorView, cache = new WeakMap<Node, Token[]>()) {
  const { state } = view;
  const decorations: Decoration[] = [];
  state.doc.descendants((node, pos) => {
    if (node.type !== state.schema.nodes.codeBlock) return !node.isTextblock;
    let ranges = cache.get(node);
    if (!ranges) {
      ranges = tokens(node);
      cache.set(node, ranges);
    }
    for (const { from, to, style } of ranges) {
      decorations.push(Decoration.inline(pos + 1 + from, pos + 1 + to, { class: style }));
    }
    return false;
  });
  const next = DecorationSet.create(state.doc, decorations);
  if (next !== DecorationSet.empty || syntaxKey.getState(state) !== DecorationSet.empty) {
    // StarterKit can otherwise append a paragraph to a note ending in code.
    view.dispatch(state.tr.setMeta(syntaxKey, next).setMeta("skipTrailingNode", true).setMeta("addToHistory", false));
  }
}

export function codeSyntaxPlugin() {
  return new Plugin<DecorationSet>({
    key: syntaxKey,
    state: {
      init: () => DecorationSet.empty,
      apply(tr, previous) {
        const refreshed = tr.getMeta(syntaxKey);
        if (refreshed) return refreshed;
        let next = previous.map(tr.mapping, tr.doc);
        // Attribute changes (including undo) have empty maps. Drop the old colors now.
        for (const [index, step] of tr.steps.entries()) {
          if (!(step instanceof AttrStep) || step.attr !== "language") continue;
          const pos = tr.mapping.slice(index + 1).map(step.pos);
          const block = tr.doc.nodeAt(pos);
          if (block?.type === tr.doc.type.schema.nodes.codeBlock) {
            next = next.remove(next.find(pos + 1, pos + block.nodeSize - 1));
          }
        }
        return next;
      },
    },
    props: {
      decorations: state => syntaxKey.getState(state),
    },
    view(view) {
      // Immutable nodes keep their tokens when typing elsewhere shifts their positions.
      const cache = new WeakMap<Node, Token[]>();
      const refresh = () => refreshCodeSyntax(view, cache);
      let timer = setTimeout(refresh, 0);
      return {
        update(view, previous) {
          if (view.state.doc === previous.doc) return;
          clearTimeout(timer);
          timer = setTimeout(refresh, 120);
        },
        destroy: () => clearTimeout(timer),
      };
    },
  });
}
