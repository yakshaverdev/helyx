import { forwardRef, useEffect, useImperativeHandle, useRef, useState, type ClipboardEvent, type DragEvent, type KeyboardEvent } from "react";
import type { Cite } from "../lib/cites";
import { isLargePaste } from "../lib/commands";
import { formatContext, type ModelEntry, type ModelMemory, type ProviderEntry } from "../lib/models";
import type { Usage } from "../lib/types";
import { Icon } from "./icons";
import { ModelPicker } from "./ModelPicker";
import { ProviderIcon } from "./providerIcons";
import { Menu, isMac, keys, useDismiss } from "./ui";

export interface ComposerHandle {
  focus: () => void;
  insert: (text: string) => void;
  isFocused: () => boolean;
}

interface ComposerProps {
  draft: string;
  setDraft: (text: string) => void;
  cites: Cite[];
  onUncite: (ref: string) => void;
  onCite: (cite: Cite) => void;
  /** `followUp`: the message waits for the end of the turn. */
  onSubmit: (text: string, followUp: boolean) => void;
  onStop: () => void;
  running: boolean;
  disabled?: boolean;
  placeholder: string;
  /** The send key: `enter`, or `mod-enter` with Enter for a new line. */
  sendKey: string;
  catalog: ModelEntry[];
  providers: ProviderEntry[];
  memory: ModelMemory;
  model: ModelEntry | null;
  effort: string | null;
  onModel: (model: ModelEntry) => void;
  onEffort: (effort: string) => void;
  onPin: (ref: string) => void;
  onProviders: () => void;
  pickerOpen: boolean;
  setPickerOpen: (open: boolean) => void;
  stashed: boolean;
  queued: number;
  usage: Usage | null;
  onSaveLargePaste: (text: string) => Promise<string>;
  /** No context meter: the composer is in a narrow column. */
  compact?: boolean;
}

const MAX_HEIGHT = 132;

/** The composer: a floating surface with the text area, the Model chip, the Effort chip, and Send. */
export const Composer = forwardRef<ComposerHandle, ComposerProps>(function Composer(p, ref) {
  const area = useRef<HTMLTextAreaElement>(null);
  const [effortOpen, setEffortOpen] = useState(false);
  const [pasting, setPasting] = useState(false);
  const modelAnchor = useDismiss<HTMLDivElement>(p.pickerOpen, () => p.setPickerOpen(false));
  const effortAnchor = useDismiss<HTMLSpanElement>(effortOpen, () => setEffortOpen(false));

  useImperativeHandle(ref, () => ({
    focus: () => area.current?.focus(),
    isFocused: () => document.activeElement === area.current,
    insert: (text: string) => {
      const el = area.current;
      const at = el?.selectionStart ?? p.draft.length;
      p.setDraft(p.draft.slice(0, at) + text + p.draft.slice(el?.selectionEnd ?? at));
      requestAnimationFrame(() => {
        el?.focus();
        el?.setSelectionRange(at + text.length, at + text.length);
      });
    },
  }));

  // The text area grows from 1 line to 6 lines.
  useEffect(() => {
    const el = area.current;
    if (!el) return;
    el.style.height = "auto";
    el.style.height = Math.min(el.scrollHeight, MAX_HEIGHT) + "px";
  }, [p.draft]);

  const canSend = (p.draft.trim() !== "" || p.cites.length > 0) && !p.disabled;
  const submit = (followUp: boolean) => canSend && p.onSubmit(p.draft, followUp);

  const onKeyDown = (e: KeyboardEvent<HTMLTextAreaElement>) => {
    const mod = isMac ? e.metaKey : e.ctrlKey;
    if (e.key === "Enter" && !e.shiftKey && !e.nativeEvent.isComposing) {
      if (p.sendKey === "mod-enter" && !mod) return;
      e.preventDefault();
      submit(e.altKey);
    } else if (e.key === "s" && mod) {
      // ⌘S stashes the draft; keep the Save dialog of a browser away.
      e.preventDefault();
    }
  };

  const onPaste = async (e: ClipboardEvent<HTMLTextAreaElement>) => {
    const text = e.clipboardData.getData("text/plain");
    if (!isLargePaste(text)) return;
    e.preventDefault();
    setPasting(true);
    try {
      const path = await p.onSaveLargePaste(text);
      const kib = Math.round(new TextEncoder().encode(text).length / 1024);
      p.onCite({ ref: `paste ${kib} KiB`, text: `[Pasted ${kib} KiB: ${path}]` });
    } finally {
      setPasting(false);
    }
  };

  const onDrop = (e: DragEvent) => {
    const files = [...e.dataTransfer.files];
    if (!files.length) return;
    e.preventDefault();
    // Tauri gives a dropped file its path; a browser gives only its name.
    p.setDraft(p.draft + files.map((f) => `@${(f as File & { path?: string }).path ?? f.name}`).join(" ") + " ");
  };

  const efforts = p.model?.efforts ?? [];
  const used = p.usage && p.usage.context_window > 0 ? Math.round((p.usage.context_tokens / p.usage.context_window) * 100) : null;

  return (
    <div className={`composer ${p.running ? "working" : ""}`} onDragOver={(e) => e.preventDefault()} onDrop={onDrop}>
      {(p.cites.length > 0 || p.stashed) && (
        <div className="cites">
          {p.cites.map((c) => (
            <span key={c.ref} className="cite">
              {c.ref}
              <button type="button" aria-label={`Remove ${c.ref}`} onClick={() => p.onUncite(c.ref)}>
                <Icon name="x" small />
              </button>
            </span>
          ))}
          {p.stashed && <span className="note">A draft is in the stash. {keys("⌘S")} gets it back.</span>}
        </div>
      )}
      <textarea
        ref={area}
        rows={1}
        aria-label="Message"
        value={p.draft}
        placeholder={pasting ? "Saving the paste to a file" : p.placeholder}
        disabled={p.disabled}
        onChange={(e) => p.setDraft(e.target.value)}
        onKeyDown={onKeyDown}
        onPaste={onPaste}
      />
      <div className="cbar">
        <div className="anchor-wide" ref={modelAnchor}>
          <button
            type="button"
            className="chip"
            aria-expanded={p.pickerOpen}
            aria-label={`Model: ${p.model?.name ?? "none"}`}
            onClick={() => (p.catalog.length ? p.setPickerOpen(!p.pickerOpen) : p.onProviders())}
          >
            {p.model && <ProviderIcon id={p.model.provider} />}
            <b>{p.model?.name ?? "No model is ready"}</b>
            <Icon name="chevD" small />
          </button>
          {p.pickerOpen && (
            <ModelPicker
              catalog={p.catalog}
              providers={p.providers}
              memory={p.memory}
              current={p.model?.ref ?? null}
              onPick={(m) => (p.setPickerOpen(false), p.onModel(m), area.current?.focus())}
              onPin={p.onPin}
              onProviders={() => (p.setPickerOpen(false), p.onProviders())}
              onClose={() => (p.setPickerOpen(false), area.current?.focus())}
            />
          )}
        </div>
        {efforts.length > 0 && p.effort && (
          <span className="anchor" ref={effortAnchor}>
            <button type="button" className="chip" aria-expanded={effortOpen} aria-label={`Effort: ${p.effort}`} onClick={() => setEffortOpen((o) => !o)}>
              <b>{p.effort}</b>
              <Icon name="chevD" small />
            </button>
            {effortOpen && (
              <Menu
                label={`Effort for ${p.model!.name}`}
                items={efforts.map((e) => ({ value: e, label: e }))}
                value={p.effort}
                width={168}
                onPick={(e) => (setEffortOpen(false), p.onEffort(e), area.current?.focus())}
              />
            )}
          </span>
        )}
        <span className="sp" />
        {p.queued > 0 && <span className="meter num">{p.queued} queued</span>}
        {!p.compact && used !== null && (
          <span className="meter num" title="Context used">
            {used}% of {formatContext(p.usage!.context_window)}
          </span>
        )}
        {p.running && !canSend ? (
          <button type="button" className="send stop" aria-label="Interrupt" title="Interrupt  esc" onClick={p.onStop}>
            <Icon name="stop" />
          </button>
        ) : (
          <button type="button" className="send" aria-label={p.running ? "Steer" : "Send"} title={p.running ? `Steer  ⏎   Follow-up  ${keys("⌥⏎")}` : "Send  ⏎"} disabled={!canSend} onClick={() => submit(false)}>
            <Icon name="up" />
          </button>
        )}
      </div>
    </div>
  );
});
