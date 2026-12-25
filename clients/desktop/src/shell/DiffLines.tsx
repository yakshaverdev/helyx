import { citeOfDiff, type Cite } from "../lib/cites";
import type { DiffLine, Hunk } from "../lib/types";
import { Icon } from "./icons";

interface DiffLinesProps {
  path: string;
  hunks: Hunk[];
  /** Puts a cite in the composer. With none, the lines have no cite button. */
  onCite?: (cite: Cite) => void;
  /** The refs that the composer holds now. */
  cited?: ReadonlySet<string>;
  /** At most this many lines are drawn; the rest is one summary line. */
  limit?: number;
  /** True when the server or decoder truncated the diff before sending all lines. */
  cut?: boolean;
}

const SIGN: Record<DiffLine["kind"], string> = { added: "+", removed: "−", context: "" };
const TONE: Record<DiffLine["kind"], string> = { added: "a", removed: "d", context: "" };

/** A diff with old and new line numbers. A line and a hunk can go to the composer as a cite. */
export function DiffLines({ path, hunks, onCite, cited, limit = 400, cut }: DiffLinesProps) {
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
          <div key={hi} role="rowgroup">
            <div className="hunk">
              <span>{hunk.header}</span>
              {onCite && (
                <button type="button" className="tbtn" onClick={() => onCite(citeOfDiff(path, hunk.lines))}>
                  Cite hunk
                </button>
              )}
            </div>
            {shown.map((line, li) => {
              const cite = citeOfDiff(path, [line]);
              return (
                <div key={li} role="row" className={`dl ${TONE[line.kind]} ${cited?.has(cite.ref) ? "cited" : ""}`}>
                  <span className="ln">{line.old ?? ""}</span>
                  <span className="ln">{line.new ?? ""}</span>
                  <span className="sg">{SIGN[line.kind]}</span>
                  <span className="cd">{line.text || " "}</span>
                  {onCite && (
                    <button type="button" className="citeb" aria-label={`Cite ${cite.ref} in the composer`} title="Cite in the composer" onClick={() => onCite(cite)}>
                      <Icon name="plus" small />
                    </button>
                  )}
                </div>
              );
            })}
          </div>
        );
      })}
      {(hidden > 0 || cut) && (
        <div className="hunk">
          <span className="num">
            {hidden > 0 && cut ? `${hidden} more lines · [cut]` : hidden > 0 ? `${hidden} more lines` : "[cut]"}
          </span>
        </div>
      )}
    </div>
  );
}

/** `+42 −11` in the diff inks. */
export function DiffCount({ added, removed }: { added: number; removed: number }) {
  return (
    <>
      <span className="add num">+{added}</span>
      {removed > 0 && <span className="del num">−{removed}</span>}
    </>
  );
}
