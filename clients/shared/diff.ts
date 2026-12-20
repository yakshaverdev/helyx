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
  for (const line of text.split("\n")) {
    if (line.startsWith(FILE_HEADER)) {
      const match = / b\/(.*)$/.exec(line);
      file = { path: match ? match[1] : line.slice(FILE_HEADER.length), hunks: [], added: 0, removed: 0 };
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
