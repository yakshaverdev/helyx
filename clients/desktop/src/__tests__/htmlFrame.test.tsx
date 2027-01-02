import { describe, expect, it } from "vitest";
import { renderToStaticMarkup } from "react-dom/server";
import { frameDocument, frameHeight } from "../lib/htmlFrame";
import type { UiBlock } from "../lib/types";
import { UiBlockView } from "../shell/Transcript";

describe("the html frame", () => {
  it("clamps height (default 360) and wraps document with CSP, valid tokens, and color scheme", () => {
    for (const [label, input, want] of [["min", 119, 120], ["mid", 480, 480], ["max", 1201, 1200], ["undef", undefined, 360], ["NaN", Number.NaN, 360]] as const) {
      expect(frameHeight(input), label).toBe(want);
    }
    const doc = frameDocument("<p>hi</p>", { ink: "#191817", float: "#ffffff", bad: "x;}</style>" }, "dark");
    for (const part of ["Content-Security-Policy", "default-src 'none'", "form-action 'none'", "base-uri 'none'", "frame-src 'none'", "--ink: #191817;", "color-scheme: dark;"]) {
      expect(doc, part).toContain(part);
    }
    expect(doc, "rejects unknown token").not.toContain("--bad");
    expect(doc.endsWith("<body><p>hi</p></body></html>"), "body suffix").toBe(true);
  });

  it("renders media, sandboxed html, and cut html blocks safely", () => {
    const cases: [string, UiBlock, string[], string[]][] = [
      ["media without url", { kind: "media", text: "[media: preview] /tmp/shot.png", mime: "image/png", path: "/tmp/shot.png", alt: "http://localhost:3000" }, ["http://localhost:3000", "/tmp/shot.png"], ["<img"]],
      ["sandboxed html", { kind: "html", text: "[html: Chart]", title: "Chart", html: "<p>hi</p>", height: 400 }, ['sandbox="allow-scripts"', "Chart", "height:400px", "Expand"], ["allow-same-origin"]],
      ["cut html", { kind: "html", text: "[html: Big]", cut: true }, ["[html: Big]"], ["<iframe"]],
      ["code_trace", { kind: "code_trace", text: "3 calls · 120 ms", duration_ms: 120, total: 3, failed: 1, calls: [{ name: "read", count: 2, ok: 2, error: 0, ms: 40 }, { name: "data_write", count: 1, ok: 0, error: 1, ms: 80 }] }, ["Code Mode · 3 calls · 120 ms", "read ×2", "0 ok, 1 err · 80 ms"], []],
      ["cut code_trace", { kind: "code_trace", text: "50 calls", duration_ms: 1000, total: 50, failed: 0, calls: [], cut: true }, ["50 calls"], ["code-trace-list"]],
    ];
    for (const [label, block, has, lacks] of cases) {
      const html = renderToStaticMarkup(<UiBlockView block={block} />);
      for (const part of has) expect(html, `${label} has ${part}`).toContain(part);
      for (const part of lacks) expect(html, `${label} lacks ${part}`).not.toContain(part);
    }
  });
});
