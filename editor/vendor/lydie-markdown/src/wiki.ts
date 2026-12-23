import type { Node } from "prosemirror-model";
import type { WikiTarget } from "./parse";

export function wikiSyntax(node: Node, inTable = false): string {
  const a = node.attrs as WikiTarget;
  let out = a.target ?? "";
  if (a.heading !== null && a.heading !== undefined) out += "#" + a.heading;
  if (a.blockId !== null && a.blockId !== undefined) out += "#^" + a.blockId;
  if (a.alias !== null && a.alias !== undefined) out += (inTable ? "\\|" : "|") + a.alias;
  return "[[" + out + "]]";
}
