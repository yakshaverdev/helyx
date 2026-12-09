import { useState, type ReactNode } from "react";
import { Bot, Check, CircleCheck, Copy, Keyboard, Mic, Monitor, Server, ShieldCheck, SlidersHorizontal, X, type LucideIcon } from "lucide-react";
import type { DesktopState, PermissionMode } from "../lib/types";
import type { Prefs } from "../lib/prefs";
import { PERMISSION_MODES, modelGroups, providerName, visibleProviders } from "../lib/providers";
import { QrCode } from "./QrCode";
import { IconButton, Kbd, copyText } from "./ui";

export type SettingsTab = "general" | "providers" | "permissions" | "voice" | "server" | "shortcuts";

const TABS: { id: SettingsTab; label: string; icon: LucideIcon }[] = [
  { id: "general", label: "General", icon: SlidersHorizontal },
  { id: "providers", label: "Providers & Models", icon: Bot },
  { id: "permissions", label: "Permissions & Safety", icon: ShieldCheck },
  { id: "voice", label: "Voice & Audio", icon: Mic },
  { id: "server", label: "Server & Pairing", icon: Server },
  { id: "shortcuts", label: "Shortcuts", icon: Keyboard },
];

export const SHORTCUTS: { keys: string; action: string }[] = [
  { keys: "⌘K", action: "Command palette and search" },
  { keys: "⌘N", action: "New thread" },
  { keys: "⇧⌘N", action: "New worktree thread" },
  { keys: "⌘B", action: "Toggle sidebar" },
  { keys: "⌘D", action: "Diff & Git drawer" },
  { keys: "⌘E", action: "Files drawer" },
  { keys: "⇧⌘H", action: "Checkpoints drawer" },
  { keys: "⌘J", action: "Terminal" },
  { keys: "⌘,", action: "Settings" },
  { keys: "⌘S", action: "Stash or restore the draft" },
  { keys: "⌘/", action: "Side chat (/btw)" },
  { keys: "⌘Z", action: "Undo the last triage action" },
  { keys: "⇧Tab", action: "Toggle Build / Plan" },
  { keys: "⇧⌘D", action: "Voice dictation" },
  { keys: "↵", action: "Send, steer, or allow" },
  { keys: "⌥↵", action: "Queue a follow-up" },
  { keys: "⇧↵", action: "New line" },
  { keys: "Esc", action: "Close overlay, deny an ask, or stop the turn" },
];

interface SettingsProps {
  tab: SettingsTab;
  setTab: (tab: SettingsTab) => void;
  prefs: Prefs;
  setPrefs: (p: Prefs) => void;
  state: DesktopState;
  onOpenLog: () => void;
  onClose: () => void;
}

function Field({ label, hint, children }: { label: string; hint?: string; children: ReactNode }) {
  return (
    <div className="field">
      <div className="field-label">
        <span>{label}</span>
        {hint && <span className="muted small">{hint}</span>}
      </div>
      <div className="field-control">{children}</div>
    </div>
  );
}

function Segmented<T extends string>({ value, options, onChange, label }: { value: T; options: { value: T; label: string }[]; onChange: (v: T) => void; label: string }) {
  return (
    <div className="seg-control small" role="radiogroup" aria-label={label}>
      {options.map((o) => (
        <button key={o.value} type="button" role="radio" aria-checked={value === o.value} className={value === o.value ? "is-active" : ""} onClick={() => onChange(o.value)}>
          {o.label}
        </button>
      ))}
    </div>
  );
}

function Switch({ checked, onChange, label }: { checked: boolean; onChange: (v: boolean) => void; label: string }) {
  return (
    <label className="toggle">
      <input type="checkbox" role="switch" aria-label={label} checked={checked} onChange={(e) => onChange(e.target.checked)} />
      <span className="toggle-track" aria-hidden><span className="toggle-thumb" /></span>
    </label>
  );
}

function ModelSelect({ value, onChange, state, label }: { value: string | null; onChange: (v: string | null) => void; state: DesktopState; label: string }) {
  return (
    <select className="native-select" aria-label={label} value={value ?? ""} onChange={(e) => onChange(e.target.value || null)}>
      <option value="">Last used</option>
      {modelGroups(state.providers).map((g) => (
        <optgroup key={g.provider.id} label={providerName(g.provider.id)}>
          {g.refs.map((r) => <option key={r} value={r}>{r}</option>)}
        </optgroup>
      ))}
    </select>
  );
}

export function SettingsModal({ tab, setTab, prefs, setPrefs, state, onOpenLog, onClose }: SettingsProps) {
  const set = <K extends keyof Prefs>(key: K, value: Prefs[K]) => setPrefs({ ...prefs, [key]: value });
  const [copied, setCopied] = useState(false);
  const [filter, setFilter] = useState("");
  const server = state.server;

  const body = (() => {
    switch (tab) {
      case "general":
        return (
          <>
            <Field label="Appearance">
              <Segmented label="Appearance" value={prefs.appearance} onChange={(v) => set("appearance", v)} options={[{ value: "system", label: "System" }, { value: "dark", label: "Dark" }, { value: "light", label: "Light" }]} />
            </Field>
            <Field label="Sidebar grouping">
              <Segmented label="Sidebar grouping" value={prefs.grouping} onChange={(v) => set("grouping", v)} options={[{ value: "inbox", label: "By Inbox Status" }, { value: "projects", label: "By Project" }]} />
            </Field>
            <Field label="Notify when approval is needed" hint="Only while the window is in the background">
              <Switch label="Notify on approval" checked={prefs.notifyOnApproval} onChange={(v) => set("notifyOnApproval", v)} />
            </Field>
            <Field label="Notify when a turn finishes">
              <Switch label="Notify on finish" checked={prefs.notifyOnFinish} onChange={(v) => set("notifyOnFinish", v)} />
            </Field>
          </>
        );
      case "providers":
        return (
          <>
            <div className="provider-table" role="table" aria-label="Providers">
              {visibleProviders(state.providers).map((p) => (
                <div key={p.id} className="provider-line" role="row">
                  <span className="provider-name">{providerName(p.id)}</span>
                  <span className="muted small">{p.harness ? "CLI subscription" : "API key"}</span>
                  <span className="spacer" />
                  {p.available ? <span className="badge tone-success"><CircleCheck size={11} aria-hidden /> Ready</span> : <span className="badge">Not set up</span>}
                </div>
              ))}
            </div>
            <Field label="Default coding model">
              <ModelSelect label="Default coding model" value={prefs.defaultModel} onChange={(v) => set("defaultModel", v)} state={state} />
            </Field>
            <Field label="Fast utility model" hint="Titles, commit messages, voice cleanup, /btw, handoff">
              <ModelSelect label="Fast utility model" value={prefs.utilityModel} onChange={(v) => set("utilityModel", v)} state={state} />
            </Field>
            <p className="muted small">OpenAI-compatible and API-key endpoints are read from the server config (<span className="mono">~/.helyx/config.exs</span>).</p>
          </>
        );
      case "permissions":
        return (
          <>
            <Field label="Default permission mode">
              <select className="native-select" aria-label="Default permission mode" value={prefs.defaultPermission} onChange={(e) => set("defaultPermission", e.target.value as PermissionMode)}>
                {PERMISSION_MODES.map((m) => <option key={m.id} value={m.id}>{m.label}</option>)}
              </select>
            </Field>
            <Field label="Worktree base branch">
              <input className="text-input mono" aria-label="Worktree base branch" value={prefs.worktreeBase} onChange={(e) => set("worktreeBase", e.target.value)} />
            </Field>
            <Field label="Branch prefix">
              <input className="text-input mono" aria-label="Branch prefix" value={prefs.branchPrefix} onChange={(e) => set("branchPrefix", e.target.value)} />
            </Field>
            <Field label="Clean up the worktree on settle" hint="Only when it has no changes">
              <Switch label="Clean up worktree on settle" checked={prefs.cleanupOnSettle} onChange={(v) => set("cleanupOnSettle", v)} />
            </Field>
          </>
        );
      case "voice":
        return (
          <>
            <Field label="Dictation mode">
              <Segmented label="Dictation mode" value={prefs.dictationMode} onChange={(v) => set("dictationMode", v)} options={[{ value: "auto", label: "Auto" }, { value: "hold", label: "Hold" }, { value: "toggle", label: "Toggle" }]} />
            </Field>
            <Field label="Speech-to-text">
              <Segmented label="Speech-to-text" value={prefs.sttBackend} onChange={(v) => set("sttBackend", v)} options={[{ value: "local", label: "Local GGUF" }, { value: "cloud", label: "Cloud" }]} />
            </Field>
            <Field label="Language">
              <input className="text-input" aria-label="Language" value={prefs.language} onChange={(e) => set("language", e.target.value)} />
            </Field>
            <Field label="Technical dictionary" hint="One term per line, up to 100">
              <textarea
                className="text-input"
                rows={4}
                aria-label="Technical dictionary"
                value={prefs.dictionary}
                onChange={(e) => set("dictionary", e.target.value.split("\n").slice(0, 100).join("\n"))}
              />
            </Field>
            <Field label="Clean up transcripts with the utility model">
              <Switch label="Clean up transcripts" checked={prefs.cleanupTranscript} onChange={(v) => set("cleanupTranscript", v)} />
            </Field>
            <Field label="Read Aloud voice">
              <input className="text-input" aria-label="Read Aloud voice" value={prefs.ttsVoice} onChange={(e) => set("ttsVoice", e.target.value)} />
            </Field>
          </>
        );
      case "server":
        return (
          <>
            <Field label="Server">
              <span className="conn">
                <span className={`dot ${server.kind === "connected" ? "dot-success" : server.kind === "error" ? "dot-error" : "dot-waiting"}`} aria-hidden />
                {server.kind === "connected" ? (server.remote ? `Remote: ${server.remote}` : "Local") : server.kind === "error" ? server.reason : server.kind === "starting" ? "Starting…" : "Reconnecting…"}
              </span>
              <button type="button" className="ghost-btn small" onClick={onOpenLog}>View Server Logs</button>
            </Field>
            {state.pairing ? (
              <div className="pairing">
                <QrCode text={state.pairing.link} />
                <div className="pairing-info">
                  <h3>Pair a mobile device</h3>
                  <p className="muted small">Scan with Helyx on iOS, or open the link on the device.</p>
                  <div className="cmd-row">
                    <code className="mono">{state.pairing.link}</code>
                    <IconButton
                      icon={copied ? Check : Copy}
                      label="Copy pairing link"
                      size={14}
                      onClick={() =>
                        copyText(state.pairing!.link).then(() => {
                          setCopied(true);
                          setTimeout(() => setCopied(false), 1500);
                        }, () => {})
                      }
                    />
                  </div>
                  <p className="pin">PIN <span className="mono">{state.pairing.pin}</span></p>
                </div>
              </div>
            ) : (
              <p className="muted">The server offers no pairing link.</p>
            )}
            {state.pairing?.devices.length ? (
              <div className="provider-table" aria-label="Paired devices">
                {state.pairing.devices.map((d) => (
                  <div key={d.name} className="provider-line">
                    <Monitor size={14} aria-hidden />
                    <span>{d.name}</span>
                    <span className="muted small">paired {new Date(d.paired_at * 1000).toLocaleDateString()}</span>
                  </div>
                ))}
              </div>
            ) : null}
          </>
        );
      case "shortcuts":
        return (
          <>
            <input className="text-input" placeholder="Search shortcuts" aria-label="Search shortcuts" value={filter} onChange={(e) => setFilter(e.target.value)} />
            <table className="shortcut-table">
              <tbody>
                {SHORTCUTS.filter((s) => !filter || s.action.toLowerCase().includes(filter.toLowerCase())).map((s) => (
                  <tr key={s.keys}>
                    <td>{s.action}</td>
                    <td><Kbd>{s.keys}</Kbd></td>
                  </tr>
                ))}
              </tbody>
            </table>
          </>
        );
    }
  })();

  return (
    <div className="scrim" onMouseDown={(e) => e.target === e.currentTarget && onClose()}>
      <div className="settings" role="dialog" aria-label="Settings" aria-modal>
        <nav className="settings-nav" aria-label="Settings sections">
          <h2>Settings</h2>
          {TABS.map((t) => {
            const Icon = t.icon;
            return (
              <button key={t.id} type="button" className={`settings-tab ${tab === t.id ? "is-active" : ""}`} aria-current={tab === t.id} onClick={() => setTab(t.id)}>
                <Icon size={14} aria-hidden /> {t.label}
              </button>
            );
          })}
        </nav>
        <div className="settings-body">
          <div className="settings-head">
            <h3>{TABS.find((t) => t.id === tab)!.label}</h3>
            <IconButton icon={X} label="Close settings (Esc)" onClick={onClose} />
          </div>
          <div className="settings-content">{body}</div>
        </div>
      </div>
    </div>
  );
}
