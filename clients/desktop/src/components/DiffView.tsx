import { MessageSquareQuote } from "lucide-react";
import { citeLines } from "../lib/diff";
import type { Hunk } from "../lib/types";

interface DiffViewProps {
  path: string;
  hunks: Hunk[];
  onCite?: (text: string) => void;
  /** At most this many lines are drawn; the rest is one summary line. */
  limit?: number;
}

export function DiffView({ path, hunks, onCite, limit = 400 }: DiffViewProps) {
  let room = limit;
  let hidden = 0;
  return (
    <div className="diff" role="table" aria-label={`Diff of ${path}`}>
      {hunks.map((hunk, hi) => {
        const shown = hunk.lines.slice(0, Math.max(0, room));
        hidden += hunk.lines.length - shown.length;
        room -= shown.length;
        if (!shown.length) return null;
        return (
          <div className="diff-hunk" key={hi}>
            <div className="diff-hunk-head">
              <span className="mono">{hunk.header}</span>
              {onCite && (
                <button type="button" className="ghost-btn small" onClick={() => onCite(citeLines(path, hunk.lines))}>
                  <MessageSquareQuote size={13} aria-hidden />
                  Cite in composer
                </button>
              )}
            </div>
            {shown.map((line, li) => (
              <div
                key={li}
                role="row"
                className={`diff-line diff-${line.kind}`}
                onDoubleClick={onCite ? () => onCite(citeLines(path, [line])) : undefined}
              >
                <span className="diff-num">{line.old ?? ""}</span>
                <span className="diff-num">{line.new ?? ""}</span>
                <span className="diff-sign" aria-hidden>{line.kind === "added" ? "+" : line.kind === "removed" ? "-" : " "}</span>
                <span className="diff-text">{line.text || " "}</span>
              </div>
            ))}
          </div>
        );
      })}
      {hidden > 0 && <div className="diff-more">{hidden} more lines</div>}
    </div>
  );
}
