import { useEffect, useState } from "react";
import { FRAME_TOKENS, frameDocument, frameHeight } from "../lib/htmlFrame";
import { Icon } from "./icons";

/** The theme of the app now: its tokens read from the root, and its color scheme. */
function readTheme(): { tokens: Record<string, string>; scheme: "light" | "dark" } {
  if (typeof document === "undefined") return { tokens: {}, scheme: "light" };
  const root = document.documentElement;
  const style = getComputedStyle(root);
  const tokens = Object.fromEntries(FRAME_TOKENS.map((name) => [name, style.getPropertyValue(`--${name}`).trim()]));
  const scheme = root.dataset.theme === "dark" || style.colorScheme === "dark" ? "dark" : "light";
  return { tokens, scheme };
}

/** Follows the theme of the app: the root's `data-theme`, and the system scheme. */
function useTheme() {
  const [theme, setTheme] = useState(readTheme);
  useEffect(() => {
    const update = () => setTheme(readTheme());
    const observer = new MutationObserver(update);
    observer.observe(document.documentElement, { attributes: true, attributeFilter: ["data-theme", "style", "class"] });
    const media = window.matchMedia?.("(prefers-color-scheme: dark)");
    media?.addEventListener("change", update);
    return () => {
      observer.disconnect();
      media?.removeEventListener("change", update);
    };
  }, []);
  return theme;
}

/**
 * A visual of the agent: its page in a sandboxed frame. `allow-scripts`
 * alone gives the page an opaque origin, so it never reaches the app.
 */
export function HtmlBlock({ title, html, height }: { title: string; html: string; height?: number }) {
  const [expanded, setExpanded] = useState(false);
  const theme = useTheme();
  const base = frameHeight(height);
  const shown = expanded ? Math.min(base * 2, 1600) : base;
  return (
    <div className="html-block">
      <div className="html-block-head">
        <span className="t" title={title}>{title}</span>
        <button type="button" className="tbtn" aria-expanded={expanded} onClick={() => setExpanded((e) => !e)}>
          <Icon name="chevR" small className={expanded ? "chev open" : "chev"} />
          {expanded ? "Collapse" : "Expand"}
        </button>
      </div>
      <iframe
        title={title}
        sandbox="allow-scripts"
        referrerPolicy="no-referrer"
        srcDoc={frameDocument(html, theme.tokens, theme.scheme)}
        style={{ height: shown }}
      />
    </div>
  );
}
