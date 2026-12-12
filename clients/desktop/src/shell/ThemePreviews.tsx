// The two previews of Settings → Appearance: the same code in the light theme
// and in the dark theme, side by side. Each one reads the tokens of its own
// theme. The code font and the code size of the root change the two at once.

import { Icon } from "./icons";

const LINES: [tone: "" | "a" | "d", before: string, after: string, sign: string, code: string][] = [
  ["", "12", "12", "", "export function greet(name) {"],
  ["d", "13", "", "−", '  return "Hello " + name;'],
  ["a", "", "13", "+", "  return `Hello, ${name}.`;"],
  ["", "14", "14", "", "}"],
];

const THEMES = [
  { value: "light", label: "Light" },
  { value: "dark", label: "Dark" },
] as const;

interface ThemePreviewsProps {
  /** The Theme setting: `light`, `dark`, or `system`. */
  theme: string;
  onPick: (theme: "light" | "dark") => void;
}

export function ThemePreviews({ theme, onPick }: ThemePreviewsProps) {
  return (
    <div className="tp-pair">
      {THEMES.map((t) => (
        <button key={t.value} type="button" className="tp-wrap" aria-pressed={theme === t.value} aria-label={`${t.label} theme`} onClick={() => onPick(t.value)}>
          <span className={`tp t-${t.value}`} data-theme={t.value}>
            <span className="tp-h">
              greet.js
              <span className="ds"><span className="add">+1</span><span className="del">−1</span></span>
            </span>
            {LINES.map(([tone, before, after, sign, code], i) => (
              <span key={i} className={`dl ${tone}`}>
                <span className="ln">{before}</span>
                <span className="ln">{after}</span>
                <span className="sg">{sign}</span>
                <span className="cd">{code}</span>
              </span>
            ))}
            <span className="tp-f">
              {t.label}
              <Icon name="check" />
            </span>
          </span>
        </button>
      ))}
    </div>
  );
}
