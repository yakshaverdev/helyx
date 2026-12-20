// The document of a sandboxed `html` UI block (`Helyx.UIBlocks.html/3`).
// The page runs in a WebView with no file access and no navigation out. Its
// own policy blocks every network load, so the page cannot send data out.

import type { Palette } from "../theme/tokens";

export { FRAME_HEIGHT, frameDocument, frameHeight } from "../../../shared/htmlFrame";

/** The theme tokens that a page can read as CSS variables, by their CSS name. */
export function frameTokens(c: Palette): Record<string, string> {
  return {
    stage: c.stage,
    shell: c.shell,
    block: c.block,
    float: c.float,
    line: c.line,
    rule: c.rule,
    ink: c.ink,
    "ink-2": c.ink2,
    "ink-3": c.ink3,
    you: c.you,
    agent: c.agent,
    "add-ink": c.addInk,
    "del-ink": c.delInk,
  };
}

/** Whether the WebView may load `url`: only the page itself, never a navigation out. */
export function frameMayLoad(url: string): boolean {
  return url === "about:blank" || url === "about:srcdoc";
}
