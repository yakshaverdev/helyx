// The document of a sandboxed `html` UI block (`Helyx.UIBlocks.html/3`).
// The frame runs with `sandbox="allow-scripts"` alone: an opaque origin, so
// the page cannot reach the app, its bridge, or the parent DOM. Its own
// policy blocks every network load, so the page cannot send data out.

/** The theme tokens that a page can read as CSS variables. */
export const FRAME_TOKENS = ["stage", "shell", "block", "float", "line", "rule", "ink", "ink-2", "ink-3", "you", "agent", "add-ink", "del-ink", "sans", "mono"] as const;

const POLICY =
  "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; media-src data: blob:; form-action 'none'; base-uri 'none'; frame-src 'none'; object-src 'none'";

/** The least, the most, and the default height of the frame, as the server clamps it. */
export const FRAME_HEIGHT = { min: 120, max: 1200, default: 360 } as const;

/** `height` clamped to the bounds of a frame; a value that is not a number is the default. */
export function frameHeight(height: unknown): number {
  if (typeof height !== "number" || !Number.isFinite(height)) return FRAME_HEIGHT.default;
  return Math.min(FRAME_HEIGHT.max, Math.max(FRAME_HEIGHT.min, Math.round(height)));
}

/**
 * The full document of the frame: the policy, the theme tokens as CSS
 * variables with their color scheme, a neutral base style, then the page.
 */
export function frameDocument(html: string, tokens: Record<string, string>, scheme: "light" | "dark"): string {
  const vars = Object.entries(tokens)
    .filter(([name, value]) => /^[a-z0-9-]+$/.test(name) && value && !/[<>{};]/.test(value))
    .map(([name, value]) => `--${name}: ${value};`)
    .join(" ");
  return [
    "<!doctype html><html><head><meta charset=\"utf-8\">",
    `<meta http-equiv="Content-Security-Policy" content="${POLICY}">`,
    "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">",
    `<style>:root { ${vars} color-scheme: ${scheme}; } `,
    "html, body { margin: 0; background: var(--float, transparent); color: var(--ink, inherit); font-family: var(--sans, system-ui, sans-serif); font-size: 14px; }",
    "body { padding: 12px; box-sizing: border-box; }</style>",
    "</head><body>",
    html,
    "</body></html>",
  ].join("");
}
