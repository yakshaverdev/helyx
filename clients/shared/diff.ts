// Unified diff text as files, hunks, and numbered lines. This is text
// parsing only: it knows the format, and nothing of where the text is from.

export interface DiffLine {
  kind: "context" | "added" | "removed";
  text: string;
  old: number | null;
  new: number | null;
}

export interface DiffHunk {
  header: string;
  oldStart: number;
  newStart: number;
  lines: DiffLine[];
}

/** One file of a unified diff, with its hunks and its counts. */
export interface DiffFile {
  path: string;
  hunks: DiffHunk[];
  added: number;
  removed: number;
}

const FILE_HEADER = "diff --git ";
const HUNK = /^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/;

/** Reads unified diff text into files and hunks with old and new line numbers. */
export function parseUnifiedDiff(text: string): DiffFile[] {
  const files: DiffFile[] = [];
  let file: DiffFile | null = null;
  let hunk: DiffHunk | null = null;
  let oldLine = 0;
  let newLine = 0;
  const rawLines = text.split("\n");
  // Drop only the single trailing empty element produced by a final newline.
  if (rawLines.length > 0 && rawLines[rawLines.length - 1] === "") rawLines.pop();
  for (const line of rawLines) {
    if (line.startsWith(FILE_HEADER)) {
      const match = / b\/(.*)$/.exec(line);
      file = { path: match ? match[1] : line.slice(FILE_HEADER.length), hunks: [], added: 0, removed: 0 };
      files.push(file);
      hunk = null;
      continue;
    }
    if (!hunk && line.startsWith("+++ ") && file) {
      const path = line.slice(4).replace(/^b\//, "");
      if (path !== "/dev/null") file.path = path;
      continue;
    }
    if (!hunk && line.startsWith("--- ")) continue;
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
    // The lines between a file header and its first hunk say nothing of a line.
    if (!hunk || !file) continue;
    const sign = line[0];
    if (sign === "+") {
      hunk.lines.push({ kind: "added", text: line.slice(1), old: null, new: newLine++ });
      file.added++;
    } else if (sign === "-") {
      hunk.lines.push({ kind: "removed", text: line.slice(1), old: oldLine++, new: null });
      file.removed++;
    } else if (sign === " " || line === "") {
      hunk.lines.push({ kind: "context", text: line.slice(1), old: oldLine++, new: newLine++ });
    }
  }
  return files;
}

/** A wire hunk decoded into numbered `DiffLine` rows with an `@@` header. */
export interface DecodedHunk {
  header: string;
  old_start: number;
  new_start: number;
  lines: DiffLine[];
}

/** A normalized `diff` UI block matching both wire `Helyx.Diff` and parsed unified diffs. */
export interface NormalizedDiffBlock {
  kind: "diff";
  text: string;
  path: string;
  added?: number;
  removed?: number;
  hunks: DecodedHunk[];
  cut?: boolean;
}

function isDiffLineObject(value: unknown): value is DiffLine {
  if (!value || typeof value !== "object") return false;
  const v = value as Record<string, unknown>;
  return (
    (v.kind === "added" || v.kind === "removed" || v.kind === "context") &&
    typeof v.text === "string" &&
    (v.old === null || typeof v.old === "number") &&
    (v.new === null || typeof v.new === "number")
  );
}

/** Maximum total lines accepted across all hunks of a wire `diff` UI block (matches `vocabulary.rs`). */
export const MAX_WIRE_DIFF_LINES = 2_000;

function isNonNegInt(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
}

/**
 * Decodes wire `diff` UI block hunks (`Helyx.Diff` signed string lines `"+..."`,
 * `"-..."`, `" ..."`, or already-decoded `DiffLine` objects with an explicit
 * `header`) into numbered rows with `@@` headers. Rejects malformed hunks or
 * blocks exceeding `maxLines` (default `MAX_WIRE_DIFF_LINES`, 2,000), returning
 * empty `hunks` so the caller falls back to `block.text` per
 * `docs/features/ui-blocks.md`.
 */
export function decodeWireDiffHunks(
  rawHunks: unknown,
  maxLines = MAX_WIRE_DIFF_LINES,
): { hunks: DecodedHunk[]; valid: boolean } {
  if (!Array.isArray(rawHunks)) return { hunks: [], valid: false };
  const hunks: DecodedHunk[] = [];
  let room = maxLines;

  for (const raw of rawHunks) {
    if (!raw || typeof raw !== "object") return { hunks: [], valid: false };
    const h = raw as Record<string, unknown>;
    if (!isNonNegInt(h.old_start) || !isNonNegInt(h.new_start) || !Array.isArray(h.lines)) {
      return { hunks: [], valid: false };
    }
    const rawLines = h.lines;
    if (rawLines.length > room) return { hunks: [], valid: false };
    room -= rawLines.length;

    const hasHeader = typeof h.header === "string" && h.header.length > 0;
    const isDecodedMock = hasHeader && rawLines.every(isDiffLineObject);
    if (!isDecodedMock && (!isNonNegInt(h.old_lines) || !isNonNegInt(h.new_lines))) {
      return { hunks: [], valid: false };
    }

    const oldStart = h.old_start;
    const newStart = h.new_start;
    const lines: DiffLine[] = [];
    let oldLine = oldStart;
    let newLine = newStart;

    for (const entry of rawLines) {
      if (isDecodedMock) {
        lines.push(entry as DiffLine);
      } else if (typeof entry === "string") {
        const sign = entry[0];
        if (sign === "+") {
          lines.push({ kind: "added", text: entry.slice(1), old: null, new: newLine++ });
        } else if (sign === "-") {
          lines.push({ kind: "removed", text: entry.slice(1), old: oldLine++, new: null });
        } else if (sign === " ") {
          lines.push({ kind: "context", text: entry.slice(1), old: oldLine++, new: newLine++ });
        } else {
          return { hunks: [], valid: false };
        }
      } else {
        return { hunks: [], valid: false };
      }
    }

    const header = hasHeader
      ? (h.header as string)
      : `@@ -${oldStart},${h.old_lines as number} +${newStart},${h.new_lines as number} @@`;

    hunks.push({ header, old_start: oldStart, new_start: newStart, lines });
  }

  return { hunks, valid: true };
}

/** Normalizes a raw `kind: "diff"` UI block from the wire into a `NormalizedDiffBlock`. */
export function normalizeDiffBlock(
  raw: Record<string, unknown>,
  maxLines = MAX_WIRE_DIFF_LINES,
): NormalizedDiffBlock {
  const path = typeof raw.path === "string" ? raw.path : "";
  const added = isNonNegInt(raw.added) ? raw.added : undefined;
  const removed = isNonNegInt(raw.removed) ? raw.removed : undefined;
  const hasTopLevel = path.length > 0 && added !== undefined && removed !== undefined;
  const { hunks, valid } = hasTopLevel ? decodeWireDiffHunks(raw.hunks, maxLines) : { hunks: [], valid: false };
  const block: NormalizedDiffBlock = {
    kind: "diff",
    text: typeof raw.text === "string" ? raw.text : "",
    path,
    hunks: valid ? hunks : [],
  };
  if (valid && added !== undefined && removed !== undefined) {
    block.added = added;
    block.removed = removed;
  }
  if (raw.cut === true) block.cut = true;
  return block;
}
