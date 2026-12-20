import { parseUnifiedDiff as parseDiffText } from "../../../shared/diff";
import type { DiffLine, Hunk } from "./types";

/** One file of a unified diff, with its hunks. */
export interface DiffFile {
  path: string;
  hunks: Hunk[];
  added: number;
  removed: number;
}

/** Reads `git diff` text into files and hunks with line numbers, in the hunk shape of the wire. */
export function parseUnifiedDiff(text: string): DiffFile[] {
  return parseDiffText(text).map((f) => ({
    ...f,
    hunks: f.hunks.map((h): Hunk => ({ header: h.header, old_start: h.oldStart, new_start: h.newStart, lines: h.lines })),
  }));
}

/** A citation of diff lines for the composer: `path:start-end` and the lines. */
export function citeLines(path: string, lines: DiffLine[]): string {
  const numbers = lines.map((l) => l.new ?? l.old).filter((n): n is number => n !== null);
  const range = numbers.length
    ? numbers[0] === numbers[numbers.length - 1]
      ? `${numbers[0]}`
      : `${numbers[0]}-${numbers[numbers.length - 1]}`
    : "";
  const body = lines.map((l) => (l.kind === "added" ? "+" : l.kind === "removed" ? "-" : " ") + l.text).join("\n");
  return `${path}${range ? ":" + range : ""}\n\`\`\`diff\n${body}\n\`\`\`\n`;
}
