// Unified diff text as files, hunks, and numbered lines, and the counts that
// a pill or a file card shows (`+42 −11`).

import type { DiffLine, GitFile } from "./types";

export interface DiffHunkView {
  header: string;
  oldStart: number;
  newStart: number;
  lines: DiffLine[];
}

/** One file of a unified diff, with its hunks. */
export interface DiffFile {
  path: string;
  hunks: DiffHunkView[];
  added: number;
  removed: number;
}

const HUNK = /^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/;

/** Reads `git diff` text into files and hunks with old and new line numbers. */
export function parseUnifiedDiff(text: string): DiffFile[] {
  const files: DiffFile[] = [];
  let file: DiffFile | null = null;
  let hunk: DiffHunkView | null = null;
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
    if (line.startsWith("--- ") || line.startsWith("index ") || line.startsWith("new file") || line.startsWith("deleted file")) continue;
    const header = HUNK.exec(line);
    if (header) {
      if (!file) {
        file = { path: "", hunks: [], added: 0, removed: 0 };
        files.push(file);
      }
      oldLine = Number(header[1]);
      newLine = Number(header[2]);
      hunk = { header: line, oldStart: oldLine, newStart: newLine, lines: [] };
      file.hunks.push(hunk);
      continue;
    }
    if (!hunk || !file) continue;
    const sign = line[0];
    if (sign === "+") {
      hunk.lines.push({ kind: "added", text: line.slice(1), old: null, new: newLine++ });
      file.added++;
    } else if (sign === "-") {
      hunk.lines.push({ kind: "removed", text: line.slice(1), old: oldLine++, new: null });
      file.removed++;
    } else if (sign === " ") {
      hunk.lines.push({ kind: "context", text: line.slice(1), old: oldLine++, new: newLine++ });
    }
  }
  return files;
}

/** The one number column of a diff line: the new number, or the old one on a removed line. */
export function lineNumber(line: DiffLine): number | null {
  return line.kind === "removed" ? line.old : line.new;
}

/** `+42 −11`, with a true minus sign. */
export function formatCounts(added: number, removed: number): string {
  return `+${added} −${removed}`;
}

export interface DiffTotals {
  files: number;
  added: number;
  removed: number;
}

export function totalsOfFiles(files: Pick<GitFile, "added" | "removed">[]): DiffTotals {
  return files.reduce<DiffTotals>(
    (t, f) => ({ files: t.files + 1, added: t.added + (f.added ?? 0), removed: t.removed + (f.removed ?? 0) }),
    { files: 0, added: 0, removed: 0 },
  );
}

/** `3 files · +42 −11`, or `1 file · +2 −0`. */
export function formatSummary(totals: DiffTotals): string {
  const noun = totals.files === 1 ? "file" : "files";
  return `${totals.files} ${noun} · ${formatCounts(totals.added, totals.removed)}`;
}

/** The status letter of a file card. */
export function statusLetter(status: string): string {
  switch (status) {
    case "added":
      return "A";
    case "deleted":
      return "D";
    case "untracked":
      return "U";
    default:
      return "M";
  }
}

/** A path cut at the start, so the file name stays: `…/shell/Composer.tsx`. */
export function cutPath(path: string, max = 36): string {
  if (path.length <= max) return path;
  const parts = path.split("/");
  let out = parts[parts.length - 1];
  for (let i = parts.length - 2; i >= 0; i--) {
    const next = `${parts[i]}/${out}`;
    if (next.length + 2 > max) break;
    out = next;
  }
  return `…/${out}`;
}
