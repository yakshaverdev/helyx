// A cite: lines of a diff or of a file that the next prompt refers to. It
// shows as a chip in the composer and goes before the text of the message.

import { citeLines } from "./diff";
import type { DiffLine } from "./types";

export interface Cite {
  /** The short form on the chip, as `token.ex:17-22`. */
  ref: string;
  /** The text that goes into the message. */
  text: string;
}

const fileName = (path: string) => path.split("/").pop() || path;

function range(numbers: number[]): string {
  if (!numbers.length) return "";
  const [first, last] = [numbers[0], numbers[numbers.length - 1]];
  return first === last ? `:${first}` : `:${first}-${last}`;
}

export function citeOfDiff(path: string, lines: DiffLine[]): Cite {
  const numbers = lines.map((l) => l.new ?? l.old).filter((n): n is number => n !== null);
  return { ref: fileName(path) + range(numbers), text: citeLines(path, lines) };
}

export function citeOfFile(path: string, line: number, text: string): Cite {
  return { ref: `${fileName(path)}:${line}`, text: `${path}:${line}\n\`\`\`\n${text}\n\`\`\`\n` };
}

/** Adds a cite once: a second cite of the same lines changes nothing. */
export function addCite(cites: Cite[], cite: Cite): Cite[] {
  return cites.some((c) => c.ref === cite.ref) ? cites : [...cites, cite];
}

/** The message that the composer sends: each cite, then the text. */
export function composeMessage(text: string, cites: Cite[]): string {
  return [...cites.map((c) => c.text.trimEnd()), text.trim()].filter(Boolean).join("\n\n");
}
