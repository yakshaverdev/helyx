import { describe, expect, it } from "vitest";
import { renderToStaticMarkup } from "react-dom/server";
import { frameDocument, frameHeight } from "../lib/htmlFrame";
import { UiBlockView } from "../shell/Transcript";

describe("the html frame", () => {
  it("clamps the height and defaults a value that is not a number", () => {
    expect(frameHeight(119)).toBe(120);
    expect(frameHeight(480)).toBe(480);
    expect(frameHeight(1201)).toBe(1200);
    expect(frameHeight(undefined)).toBe(360);
    expect(frameHeight(Number.NaN)).toBe(360);
  });

  it("wraps the page with the policy, the theme tokens, and the color scheme", () => {
    const doc = frameDocument("<p>hi</p>", { ink: "#191817", float: "#ffffff", bad: "x;}</style>" }, "dark");
    expect(doc).toContain("Content-Security-Policy");
    expect(doc).toContain("default-src 'none'");
    expect(doc).toContain("form-action 'none'");
    expect(doc).toContain("base-uri 'none'");
    expect(doc).toContain("frame-src 'none'");
    expect(doc).toContain("--ink: #191817;");
    expect(doc).toContain("color-scheme: dark;");
    expect(doc).not.toContain("--bad");
    expect(doc.endsWith("<body><p>hi</p></body></html>")).toBe(true);
  });

  it("draws a media block with path and no url without a broken image tag", () => {
    const html = renderToStaticMarkup(
      <UiBlockView block={{ kind: "media", text: "[media: preview] /tmp/shot.png", mime: "image/png", path: "/tmp/shot.png", alt: "http://localhost:3000" }} />,
    );
    expect(html).not.toContain("<img");
    expect(html).toContain("http://localhost:3000");
    expect(html).toContain("/tmp/shot.png");
  });

  it("draws an html block in a frame with scripts and no same origin", () => {
    const html = renderToStaticMarkup(<UiBlockView block={{ kind: "html", text: "[html: Chart]", title: "Chart", html: "<p>hi</p>", height: 400 }} />);
    expect(html).toContain('sandbox="allow-scripts"');
    expect(html).not.toContain("allow-same-origin");
    expect(html).toContain("Chart");
    expect(html).toContain("height:400px");
    expect(html).toContain("Expand");
  });

  it("draws a cut html block as its text", () => {
    const html = renderToStaticMarkup(<UiBlockView block={{ kind: "html", text: "[html: Big]", cut: true }} />);
    expect(html).not.toContain("<iframe");
    expect(html).toContain("[html: Big]");
  });
});
