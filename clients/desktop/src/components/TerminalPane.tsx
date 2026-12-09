import { useEffect, useRef, useState } from "react";
import { Eraser, Plus, SquareTerminal, X } from "lucide-react";
import { IconButton } from "./ui";

/**
 * The bottom terminal pane. A PTY source (`Helyx.Terminal`) streams into
 * `write`; until one is wired, the pane echoes input and says so.
 */
export function TerminalPane({ cwd, onClose }: { cwd: string | null; onClose: () => void }) {
  const [tabs, setTabs] = useState([{ id: 1, lines: [] as string[] }]);
  const [active, setActive] = useState(1);
  const [input, setInput] = useState("");
  const [height, setHeight] = useState(240);
  const drag = useRef<{ y: number; h: number } | null>(null);
  const body = useRef<HTMLDivElement>(null);
  const tab = tabs.find((t) => t.id === active) ?? tabs[0];

  useEffect(() => {
    body.current?.scrollTo(0, body.current.scrollHeight);
  }, [tab.lines.length]);

  useEffect(() => {
    const move = (e: PointerEvent) => drag.current && setHeight(Math.min(480, Math.max(140, drag.current.h + drag.current.y - e.clientY)));
    const up = () => (drag.current = null);
    window.addEventListener("pointermove", move);
    window.addEventListener("pointerup", up);
    return () => {
      window.removeEventListener("pointermove", move);
      window.removeEventListener("pointerup", up);
    };
  }, []);

  const write = (lines: string[]) => setTabs((all) => all.map((t) => (t.id === tab.id ? { ...t, lines: [...t.lines, ...lines] } : t)));

  return (
    <section className="terminal" style={{ height }} aria-label="Terminal">
      <div className="terminal-resize" role="separator" aria-orientation="horizontal" aria-label="Resize terminal" onPointerDown={(e) => (e.preventDefault(), (drag.current = { y: e.clientY, h: height }))} />
      <div className="terminal-head">
        {tabs.map((t) => (
          <button key={t.id} type="button" className={`term-tab ${t.id === tab.id ? "is-active" : ""}`} onClick={() => setActive(t.id)}>
            <SquareTerminal size={12} aria-hidden /> zsh {t.id}
          </button>
        ))}
        <IconButton icon={Plus} label="New terminal" size={13} onClick={() => {
          const id = Math.max(...tabs.map((t) => t.id)) + 1;
          setTabs([...tabs, { id, lines: [] }]);
          setActive(id);
        }} />
        <span className="spacer" />
        <span className="muted small mono">{cwd ?? "~"}</span>
        <IconButton icon={Eraser} label="Clear" size={13} onClick={() => setTabs((all) => all.map((t) => (t.id === tab.id ? { ...t, lines: [] } : t)))} />
        <IconButton icon={X} label="Close terminal (⌘J)" size={13} onClick={onClose} />
      </div>
      <div className="terminal-body mono" ref={body} onClick={() => body.current?.querySelector("input")?.focus()}>
        <div className="muted">PTY streaming connects to Helyx.Terminal; this pane echoes until then.</div>
        {tab.lines.map((l, i) => <div key={i}>{l}</div>)}
        <form className="term-prompt" onSubmit={(e) => (e.preventDefault(), write([`$ ${input}`, ...(input ? ["(no PTY attached)"] : [])]), setInput(""))}>
          <span aria-hidden>$</span>
          <input className="bare-input mono" aria-label="Terminal input" value={input} onChange={(e) => setInput(e.target.value)} spellCheck={false} autoComplete="off" />
        </form>
      </div>
    </section>
  );
}
