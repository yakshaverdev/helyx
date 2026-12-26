import { citeOfFile } from "../../../../clients/desktop/src/lib/cites";
import { DiffLines } from "../../../../clients/desktop/src/shell/DiffLines";
import { Icon } from "../../../../clients/desktop/src/shell/icons";
import type { InspectorDetailProps } from "../../../../clients/desktop/src/shell/regions";
import { useChanges } from "./changes";
import { fileTextOf, workspaceOf } from "./workspace";

const sameFile = (a: string, b: string) => a === b || a.endsWith("/" + b) || b.endsWith("/" + a);

/**
 * The File pane: what the thread knows of one file. It shows the uncommitted
 * diff of the file, then the text that the agent last read or wrote, with a
 * cite button on each line. Helyx has no file tree in version 1.
 */
export function FilePane({ api, arg }: InspectorDetailProps) {
  const path = typeof arg === "string" ? arg : "";
  const facts = workspaceOf(api.state, api.thread);
  const { files } = useChanges(api, "uncommitted");
  const changed = files?.find((f) => sameFile(f.path, path)) ?? null;
  const text = fileTextOf(api.turns, path);
  const lines = text?.split("\n") ?? [];

  return (
    <div className="pane-body scroll">
      {changed && (
        <div className="file">
          <div className="file-head still">
            <span className="p"><bdi>Uncommitted changes</bdi></span>
          </div>
          <DiffLines path={changed.path} hunks={changed.hunks} onCite={api.cite} cited={api.cited} cut={changed.cut} />
        </div>
      )}
      {text !== null && (
        <div className="pv">
          {lines.map((line, i) => {
            const cite = citeOfFile(path, i + 1, line);
            return (
              <div key={i} className={`dl ${api.cited.has(cite.ref) ? "cited" : ""}`}>
                <span className="ln">{i + 1}</span>
                <span />
                <span className="cd">{line || " "}</span>
                <button type="button" className="citeb" aria-label={`Cite line ${i + 1}`} title="Cite in the composer" onClick={() => api.cite(cite)}>
                  <Icon name="plus" small />
                </button>
              </div>
            );
          })}
        </div>
      )}
      {!changed && text === null && <div className="mp-empty">The thread did not read or change this file.<br />Ask the agent to read it, and its text shows here.</div>}
      {facts && (
        <button type="button" className="btn quiet" onClick={() => api.bridge.openInFinder(`${facts.cwd}/${path}`).catch((e) => api.toast(String(e instanceof Error ? e.message : e)))}>
          Show the file in its folder
        </button>
      )}
    </div>
  );
}
