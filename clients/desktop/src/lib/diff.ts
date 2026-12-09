import type { DiffLine, Hunk } from "./types";

/** One file of a unified diff, with its hunks. */
export interface DiffFile {
  path: string;
  hunks: Hunk[];
  added: number;
  removed: number;
}

const HUNK = /^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@(.*)$/;

/** Reads `git diff` text into files and hunks with line numbers. */
export function parseUnifiedDiff(text: string): DiffFile[] {
  const files: DiffFile[] = [];
  let file: DiffFile | null = null;
  let hunk: Hunk | null = null;
  let oldLine = 0;
  let newLine = 0;
  for (const line of text.split("\n")) {
    if (line.startsWith("diff --git ")) {
      const match = / b\/(.*)$/.exec(line);
      file = { path: match ? match[1] : line.slice(11), hunks: [], added: 0, removed: 0 };
      files.push(file);
      hunk = null;
      continue;
    }
    if (line.startsWith("+++ ") && file) {
      const path = line.slice(4).replace(/^b\//, "");
      if (path !== "/dev/null") file.path = path;
      continue;
    }
    if (line.startsWith("--- ")) continue;
    const header = HUNK.exec(line);
    if (header) {
      if (!file) {
        file = { path: "", hunks: [], added: 0, removed: 0 };
        files.push(file);
      }
      oldLine = Number(header[1]);
      newLine = Number(header[2]);
      hunk = { header: line, old_start: oldLine, new_start: newLine, lines: [] };
      file.hunks.push(hunk);
      continue;
    }
    if (!hunk || !file) continue;
    const sign = line[0];
    let entry: DiffLine | null = null;
    if (sign === "+") {
      entry = { kind: "added", text: line.slice(1), old: null, new: newLine++ };
      file.added++;
    } else if (sign === "-") {
      entry = { kind: "removed", text: line.slice(1), old: oldLine++, new: null };
      file.removed++;
    } else if (sign === " " || line === "") {
      entry = { kind: "context", text: line.slice(1), old: oldLine++, new: newLine++ };
    }
    if (entry) hunk.lines.push(entry);
  }
  for (const f of files) {
    for (const h of f.hunks) {
      // `split` leaves one empty line after the last newline of the text.
      while (h.lines.length && h.lines[h.lines.length - 1].kind === "context" && h.lines[h.lines.length - 1].text === "") {
        h.lines.pop();
      }
    }
  }
  return files;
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
