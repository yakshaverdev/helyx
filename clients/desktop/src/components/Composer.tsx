import { forwardRef, useEffect, useImperativeHandle, useRef, useState, type ClipboardEvent, type DragEvent, type KeyboardEvent } from "react";
import { ArrowUp, Archive, Bot, CornerDownRight, Hammer, ListChecks, Mic, Paperclip, ShieldCheck, Square } from "lucide-react";
import type { InteractionMode, PermissionMode, Provider } from "../lib/types";
import { isLargePaste } from "../lib/commands";
import { PERMISSION_MODES, modelGroups, providerName } from "../lib/providers";
import { formatDuration } from "../lib/inbox";
import type { ComposerControlSlot, ShellApi } from "../shell/slots";
import { IconButton, Select, modKey, type SelectOption } from "./ui";

export interface ComposerHandle {
  focus: () => void;
  insert: (text: string) => void;
  isFocused: () => boolean;
}

interface ComposerProps {
  draft: string;
  setDraft: (text: string) => void;
  onSubmit: (text: string, followUp: boolean) => void;
  onStop: () => void;
  running: boolean;
  disabled?: boolean;
  placeholder?: string;
  providers: Provider[];
  model: string | null;
  onModel: (model: string) => void;
  permission: PermissionMode;
  onPermission: (mode: PermissionMode) => void;
  interaction: InteractionMode;
  onInteraction: (mode: InteractionMode) => void;
  stashed: boolean;
  onSaveLargePaste: (text: string) => Promise<string>;
  onAttach: () => void;
  recording: number | null;
  onVoice: () => void;
  controls: ComposerControlSlot[];
  api: ShellApi;
  usage?: { context_tokens: number; context_window: number } | null;
  queued?: number;
}

export const Composer = forwardRef<ComposerHandle, ComposerProps>(function Composer(p, ref) {
  const area = useRef<HTMLTextAreaElement>(null);
  const [focused, setFocused] = useState(false);
  const [pasting, setPasting] = useState(false);

  useImperativeHandle(ref, () => ({
    focus: () => area.current?.focus(),
    isFocused: () => document.activeElement === area.current,
    insert: (text: string) => {
      const el = area.current;
      if (!el) return;
      const start = el.selectionStart ?? p.draft.length;
      const end = el.selectionEnd ?? p.draft.length;
      const before = p.draft.slice(0, start);
      const pad = before && !before.endsWith("\n") ? "\n" : "";
      p.setDraft(before + pad + text + p.draft.slice(end));
      requestAnimationFrame(() => {
        el.focus();
        const at = (before + pad + text).length;
        el.setSelectionRange(at, at);
      });
    },
  }));

  // Auto-grow up to 40% of the window.
  useEffect(() => {
    const el = area.current;
    if (!el) return;
    el.style.height = "auto";
    el.style.height = Math.min(el.scrollHeight, window.innerHeight * 0.4) + "px";
  }, [p.draft]);

  const submit = (followUp: boolean) => {
    if (!p.draft.trim() || p.disabled) return;
    p.onSubmit(p.draft, followUp);
  };

  const onKeyDown = (e: KeyboardEvent<HTMLTextAreaElement>) => {
    if (e.key === "Enter" && !e.shiftKey && !e.nativeEvent.isComposing) {
      e.preventDefault();
      submit(e.altKey);
    } else if (e.key === "Escape" && !p.draft) {
      area.current?.blur();
    } else if (e.key === "s" && modKey(e)) {
      // ⌘S is global; keep the browser's Save dialog away.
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
      const kb = Math.round(new TextEncoder().encode(text).length / 1024);
      insertAtCursor(`[Pasted ${kb} KiB → ${path}]`);
    } finally {
      setPasting(false);
    }
  };

  const insertAtCursor = (text: string) => {
    const el = area.current;
    const at = el?.selectionStart ?? p.draft.length;
    p.setDraft(p.draft.slice(0, at) + text + p.draft.slice(el?.selectionEnd ?? at));
  };

  const onDrop = (e: DragEvent) => {
    const files = [...e.dataTransfer.files];
    if (!files.length) return;
    e.preventDefault();
    // Tauri gives dropped files a path; a browser gives only a name.
    const refs = files.map((f) => `@${(f as File & { path?: string }).path ?? f.name}`).join(" ");
    insertAtCursor(refs + " ");
  };

  const modelOptions: SelectOption<string>[] = modelGroups(p.providers).flatMap((g) =>
    g.refs.map((ref) => ({
      value: ref,
      label: ref.slice(g.provider.id.length + 1),
      group: providerName(g.provider.id),
      badge: g.provider.harness ? "subscription" : "API key",
    })),
  );
  const permissionOptions: SelectOption<PermissionMode>[] = PERMISSION_MODES.map((m) => ({ value: m.id, label: m.label, detail: m.detail }));
  const plan = p.interaction === "plan";
  const contextPct = p.usage ? Math.round((p.usage.context_tokens / p.usage.context_window) * 100) : null;

  return (
    <div
      className={`composer ${focused ? "is-focused" : ""} ${p.disabled ? "is-disabled" : ""}`}
      onDragOver={(e) => e.preventDefault()}
      onDrop={onDrop}
    >
      {p.stashed && (
        <div className="composer-note">
          <Archive size={12} aria-hidden /> Draft stashed · <kbd className="kbd">⌘S</kbd> to restore
        </div>
      )}
      {p.queued ? (
        <div className="composer-note">
          <CornerDownRight size={12} aria-hidden /> {p.queued} queued for the running turn
        </div>
      ) : null}
      <textarea
        ref={area}
        className="composer-input"
        aria-label="Message"
        rows={1}
        value={p.draft}
        placeholder={pasting ? "Saving paste to a file…" : p.placeholder ?? "Ask Helyx to build, fix, or explain… (/btw, /handoff)"}
        disabled={p.disabled}
        onChange={(e) => p.setDraft(e.target.value)}
        onKeyDown={onKeyDown}
        onPaste={onPaste}
        onFocus={() => setFocused(true)}
        onBlur={() => setFocused(false)}
      />
      <div className="composer-bar">
        <div className="composer-controls">
          {modelOptions.length > 0 && p.model ? (
            <Select label="Model" icon={Bot} value={p.model} options={modelOptions} onChange={p.onModel} disabled={p.disabled} />
          ) : (
            <span className="pill is-static">No model ready</span>
          )}
          <Select label="Permission mode" icon={ShieldCheck} value={p.permission} options={permissionOptions} onChange={p.onPermission} disabled={p.disabled} />
          <button
            type="button"
            className={`pill pill-button ${plan ? "is-plan" : ""}`}
            aria-pressed={plan}
            title="Build / Plan (⇧Tab)"
            disabled={p.disabled}
            onClick={() => p.onInteraction(plan ? "default" : "plan")}
          >
            {plan ? <ListChecks size={13} aria-hidden /> : <Hammer size={13} aria-hidden />}
            <span className="pill-text">{plan ? "Plan" : "Build"}</span>
          </button>
          {p.controls.map((c) => {
            const Control = c.render;
            return <Control key={c.id} api={p.api} />;
          })}
        </div>
        <div className="composer-actions">
          {contextPct !== null && (
            <span className="context-meter mono" title={`${p.usage!.context_tokens.toLocaleString()} of ${p.usage!.context_window.toLocaleString()} tokens`}>
              {contextPct}%
            </span>
          )}
          <IconButton icon={Paperclip} label="Attach file" onClick={p.onAttach} disabled={p.disabled} />
          {p.recording !== null ? (
            <button type="button" className="rec-btn" onClick={p.onVoice} aria-label="Stop dictation">
              <span className="rec-dot" aria-hidden />
              <span className="mono">{formatDuration(p.recording)}</span>
            </button>
          ) : (
            <IconButton icon={Mic} label="Voice dictation" shortcut="⇧⌘D" onClick={p.onVoice} disabled={p.disabled} />
          )}
          {p.running && !p.draft.trim() ? (
            <button type="button" className="send-btn is-stop" aria-label="Stop turn (Esc)" title="Stop (Esc)" onClick={p.onStop}>
              <Square size={12} fill="currentColor" aria-hidden />
            </button>
          ) : (
            <button
              type="button"
              className="send-btn"
              aria-label={p.running ? "Steer (↵)" : "Send (↵)"}
              title={p.running ? "Steer (↵) · Follow-up (⌥↵)" : "Send (↵)"}
              disabled={!p.draft.trim() || p.disabled}
              onClick={() => submit(false)}
            >
              {p.running ? <CornerDownRight size={15} aria-hidden /> : <ArrowUp size={15} strokeWidth={2.25} aria-hidden />}
            </button>
          )}
        </div>
      </div>
    </div>
  );
});
