import { forwardRef, useEffect, useImperativeHandle, useMemo, useRef, useState, type ClipboardEvent, type DragEvent, type KeyboardEvent, type ReactNode } from "react";
import type { Cite } from "../lib/cites";
import { applySlashCommand, filterSlashCommands, isLargePaste, slashQuery, type SlashCommand } from "../lib/commands";
import type { ModelEntry, ModelMemory, ProviderEntry } from "../lib/models";
import { Icon } from "./icons";
import { ModelPicker } from "./ModelPicker";
import { ProviderIcon } from "./providerIcons";
import { IconButton, isMac, keys, useDismiss } from "./ui";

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
  onSaveLargePaste: (text: string) => Promise<string>;
  /** Opens the file dialog of the system. The paths go in the draft as cites. */
  onAttach: () => void;
  /** Starts or stops dictation. None: this build has no dictation, and the button is not there. */
  onDictate?: () => void;
  /** The modes at an elevated value that the foot of the model popover holds. Each one shows in the bar, so it is never hidden. */
  elevated: { key: string; label: string; detail: string }[];
  /** What a product puts in the foot of the model popover. */
  pickerFoot?: ReactNode;
  /** The target strip: the lower part of the card. */
  tray?: ReactNode;
  /** Slash commands and skills available for `/` autocomplete. */
  commands?: SlashCommand[];
  /** The hero of the new-thread stage: a higher text area. */
  hero?: boolean;
}

const MAX_HEIGHT = 132;

/**
 * The composer: one floating card. The text area is at the top. The bar has
 * `+` on the left, and on the right the Model chip with the thinking level,
 * then Send. The target strip is the lower part of the card.
 */
export const Composer = forwardRef<ComposerHandle, ComposerProps>(function Composer(p, ref) {
  const area = useRef<HTMLTextAreaElement>(null);
  const slashPop = useRef<HTMLDivElement>(null);
  const [pasting, setPasting] = useState(false);
  const [slashIndex, setSlashIndex] = useState(0);
  const [dismissedQuery, setDismissedQuery] = useState<string | null>(null);
  const modelAnchor = useDismiss<HTMLDivElement>(p.pickerOpen, () => p.setPickerOpen(false));

  const query = p.disabled ? null : slashQuery(p.draft);
  const slashMatches = useMemo(
    () => (query !== null ? filterSlashCommands(p.commands ?? [], query) : []),
    [query, p.commands],
  );
  const slashOpen = query !== null && slashMatches.length > 0 && dismissedQuery !== query;
  const activeSlash = slashMatches.length > 0 ? Math.min(slashIndex, slashMatches.length - 1) : 0;

  useEffect(() => {
    setSlashIndex(0);
    if (query === null) setDismissedQuery(null);
  }, [query]);

  const pickSlash = (cmd: SlashCommand) => {
    const next = applySlashCommand(cmd);
    p.setDraft(next);
    setDismissedQuery(null);
    requestAnimationFrame(() => {
      const el = area.current;
      el?.focus();
      el?.setSelectionRange(next.length, next.length);
    });
  };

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

  // Keep the highlighted slash option scrolled into view during keyboard navigation.
  useEffect(() => {
    if (!slashOpen) return;
    slashPop.current?.querySelector(".act")?.scrollIntoView({ block: "nearest" });
  }, [slashOpen, activeSlash]);

  const canSend = (p.draft.trim() !== "" || p.cites.length > 0) && !p.disabled;
  const submit = (followUp: boolean) => canSend && p.onSubmit(p.draft, followUp);

  const onKeyDown = (e: KeyboardEvent<HTMLTextAreaElement>) => {
    const mod = isMac ? e.metaKey : e.ctrlKey;
    if (slashOpen && !e.nativeEvent.isComposing) {
      if (e.key === "ArrowDown") {
        e.preventDefault();
        e.stopPropagation();
        setSlashIndex((i) => (i + 1) % slashMatches.length);
        return;
      }
      if (e.key === "ArrowUp") {
        e.preventDefault();
        e.stopPropagation();
        setSlashIndex((i) => (i - 1 + slashMatches.length) % slashMatches.length);
        return;
      }
      if (e.key === "Escape") {
        e.preventDefault();
        e.stopPropagation();
        setDismissedQuery(query);
        return;
      }
      const chosen = slashMatches[activeSlash];
      const exactMatch = query !== null && chosen?.name.toLowerCase() === query.toLowerCase();
      if (chosen && ((e.key === "Tab" && !e.shiftKey) || (e.key === "Enter" && !e.shiftKey && !mod && !exactMatch))) {
        e.preventDefault();
        e.stopPropagation();
        pickSlash(chosen);
        return;
      }
    }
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

  const level = p.model && p.model.efforts.length > 0 ? p.effort : null;
  const togglePicker = () => (p.catalog.length ? p.setPickerOpen(!p.pickerOpen) : p.onProviders());

  return (
    <div className={`composer ${p.running ? "working" : ""} ${p.hero ? "tall" : ""}`} onDragOver={(e) => e.preventDefault()} onDrop={onDrop}>
      {slashOpen && (
        <div ref={slashPop} className="pop up fresh slash-pop" role="listbox" aria-label="Slash commands">
          {slashMatches.map((cmd, i) => (
            <button
              key={cmd.name}
              type="button"
              role="option"
              aria-selected={i === activeSlash}
              className={`mi slash-row ${i === activeSlash ? "act" : ""}`}
              onMouseMove={() => setSlashIndex(i)}
              onMouseDown={(e) => e.preventDefault()}
              onClick={() => pickSlash(cmd)}
            >
              <span className="slash-name mono">/{cmd.name}</span>
              {cmd.hint && <span className="slash-hint mono">{cmd.hint}</span>}
              {cmd.description && <span className="slash-desc">{cmd.description}</span>}
              <span className="slash-src">{cmd.source === "builtin" ? "helyx" : cmd.source}</span>
            </button>
          ))}
        </div>
      )}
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
        <IconButton icon="plus" label="Attach or cite files" shortcut="⌥⌘A" disabled={p.disabled} onClick={p.onAttach} />
        <span className="sp" />
        {p.queued > 0 && <span className="meter num">{p.queued} queued</span>}
        <div className="anchor-wide" ref={modelAnchor}>
          {p.elevated.map((mode) => (
            <button key={mode.key} type="button" className="elev" title={`${mode.label}: ${mode.detail}`} onClick={togglePicker}>
              <Icon name="shieldFill" small />
              {mode.label}
            </button>
          ))}
          <button
            type="button"
            className="mchip"
            aria-haspopup="dialog"
            aria-expanded={p.pickerOpen}
            aria-label={`Model: ${p.model?.name ?? "none"}${level ? `, thinking level ${level}` : ""}`}
            onClick={togglePicker}
          >
            {p.model && <ProviderIcon id={p.model.provider} />}
            <span className="n">{p.model?.name ?? "No model is ready"}</span>
            {level && <span className="e">· {level}</span>}
            <Icon name="chevD" small />
          </button>
          {p.pickerOpen && (
            <ModelPicker
              catalog={p.catalog}
              providers={p.providers}
              memory={p.memory}
              current={p.model}
              effort={p.effort}
              onPick={p.onModel}
              onEffort={p.onEffort}
              onPin={p.onPin}
              onProviders={() => (p.setPickerOpen(false), p.onProviders())}
              onClose={() => (p.setPickerOpen(false), area.current?.focus())}
              foot={p.pickerFoot}
            />
          )}
        </div>
        {p.onDictate && <IconButton icon="mic" label="Dictation" shortcut="⇧⌘D" onClick={p.onDictate} />}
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
      {p.tray}
    </div>
  );
});
