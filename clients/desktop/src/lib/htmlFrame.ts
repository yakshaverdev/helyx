// The document of a sandboxed `html` UI block (`Helyx.UIBlocks.html/3`).
// The frame runs with `sandbox="allow-scripts"` alone: an opaque origin, so
// the page cannot reach the app, its bridge, or the parent DOM. Its own
// policy blocks every network load, so the page cannot send data out.

/** The theme tokens that a page can read as CSS variables. */
export const FRAME_TOKENS = ["stage", "shell", "block", "float", "line", "rule", "ink", "ink-2", "ink-3", "you", "agent", "add-ink", "del-ink", "sans", "mono"] as const;

export { FRAME_HEIGHT, frameDocument, frameHeight } from "../../../shared/htmlFrame";
