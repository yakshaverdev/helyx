import { describe, expect, it } from "vitest";
import { frameDocument, frameHeight, frameMayLoad } from "../lib/htmlFrame";

describe("the html frame", () => {
  it("clamps the height and defaults a value that is not a number", () => {
    expect(frameHeight(119)).toBe(120);
    expect(frameHeight(480)).toBe(480);
    expect(frameHeight(1201)).toBe(1200);
    expect(frameHeight(undefined)).toBe(360);
  });

  it("wraps the page with the policy, the theme tokens, and the color scheme", () => {
    const doc = frameDocument("<p>hi</p>", { ink: "#191817", bad: "x;}</style>" }, "dark");
    expect(doc).toContain("default-src 'none'");
    expect(doc).toContain("--ink: #191817;");
    expect(doc).toContain("color-scheme: dark;");
    expect(doc).not.toContain("--bad");
    expect(doc.endsWith("<body><p>hi</p></body></html>")).toBe(true);
  });

  it("loads only the page itself, never a navigation out", () => {
    expect(frameMayLoad("about:blank")).toBe(true);
    expect(frameMayLoad("https://example.com/")).toBe(false);
    expect(frameMayLoad("file:///etc/hosts")).toBe(false);
    expect(frameMayLoad("javascript:alert(1)")).toBe(false);
  });
});
