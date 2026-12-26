// Unified diff text as files, hunks, and numbered lines, and the counts that
// a pill or a file card shows (`+42 −11`).

import type { DiffLine } from "./types";

export { parseUnifiedDiff, type DiffFile } from "../../../shared/diff";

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

export function totalsOfFiles(files: { added: number | null; removed: number | null }[]): DiffTotals {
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
