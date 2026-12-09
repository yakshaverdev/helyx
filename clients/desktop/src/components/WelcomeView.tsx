import { useState, type ReactNode } from "react";
import { AlertTriangle, Check, CircleCheck, Copy, FileText, Folder, RefreshCw, TerminalSquare } from "lucide-react";
import type { DesktopState, Provider } from "../lib/types";
import { providerName, readyProviders, visibleProviders } from "../lib/providers";
import { basename } from "../lib/inbox";
import type { NewSessionOptionSlot } from "../shell/slots";
import { Spinner, copyText } from "./ui";

/** The full-window state while the server is not connected. */
export function ServerGate({ state, onRetry, onOpenLog }: { state: DesktopState; onRetry: () => void; onOpenLog: (path: string) => void }) {
  const server = state.server;
  if (server.kind === "error") {
    return (
      <div className="gate">
        <div className="gate-card" role="alert">
          <AlertTriangle size={20} className="tone-error" aria-hidden />
          <h1>Server unavailable</h1>
          <p className="gate-reason">{server.reason}</p>
          <div className="gate-actions">
            {server.log_path && (
              <button type="button" className="ghost-btn" onClick={() => onOpenLog(server.log_path!)}>
                <FileText size={14} aria-hidden /> Open Server Log
              </button>
            )}
            <button type="button" className="primary-btn" onClick={onRetry}>
              <RefreshCw size={14} aria-hidden /> Retry
            </button>
          </div>
          {server.log_path && <p className="muted mono small">{server.log_path}</p>}
        </div>
      </div>
    );
  }
  return (
    <div className="gate">
      <div className="gate-splash">
        <Spinner size={18} />
        <span>{server.kind === "reconnecting" ? "Reconnecting to Helyx server…" : "Starting Helyx server…"}</span>
      </div>
    </div>
  );
}

function ProviderCard({ provider, onRecheck }: { provider: Provider; onRecheck: () => void }) {
  const [copied, setCopied] = useState(false);
  return (
    <div className="provider-card">
      <div className="provider-head">
        <TerminalSquare size={15} aria-hidden />
        <span className="provider-name">{providerName(provider.id)}</span>
        {provider.available ? (
          <span className="badge tone-success"><CircleCheck size={11} aria-hidden /> Ready</span>
        ) : (
          <span className="badge">Not set up</span>
        )}
      </div>
      {!provider.available && provider.setup_command && (
        <div className="cmd-row">
          <code className="mono">{provider.setup_command}</code>
          <button
            type="button"
            className="ghost-btn small"
            onClick={() =>
              copyText(provider.setup_command!).then(() => {
                setCopied(true);
                setTimeout(() => setCopied(false), 1500);
              }, () => {})
            }
          >
            {copied ? <Check size={13} aria-hidden /> : <Copy size={13} aria-hidden />}
            {copied ? "Copied" : "Copy"}
          </button>
          <button type="button" className="ghost-btn small" onClick={onRecheck}>
            <RefreshCw size={13} aria-hidden /> Re-check
          </button>
        </div>
      )}
    </div>
  );
}

interface WelcomeProps {
  state: DesktopState;
  cwd: string | null;
  onChooseFolder: () => void;
  onPickRecent: (path: string) => void;
  onRecheck: () => void;
  optionSlots: NewSessionOptionSlot[];
  options: Record<string, unknown>;
  setOption: (key: string, value: unknown) => void;
  composer: ReactNode;
}

export function WelcomeView(p: WelcomeProps) {
  const ready = readyProviders(p.state.providers);
  const isGit = !!(p.cwd && p.state.git_projects[p.cwd]);
  return (
    <div className="welcome">
      <div className="welcome-inner">
        <h1 className="welcome-title">Helyx Code</h1>
        <p className="welcome-sub">Start a thread in a project. The agent works in your folder or in a fresh worktree.</p>

        {ready.length === 0 ? (
          <section className="onboarding" aria-label="Set up a provider">
            <h2>Set up a provider</h2>
            <p className="muted">Helyx runs your coding agents through their own CLIs. Install and sign in to at least one, then re-check.</p>
            <div className="provider-cards">
              {visibleProviders(p.state.providers).map((prov) => <ProviderCard key={prov.id} provider={prov} onRecheck={p.onRecheck} />)}
            </div>
          </section>
        ) : null}

        <div className="project-bar">
          <div className="project-pick">
            <Folder size={14} aria-hidden />
            {p.cwd ? (
              <span className="project-path" title={p.cwd}>
                <span className="project-name">{basename(p.cwd)}</span>
                <span className="muted mono small">{p.cwd}</span>
              </span>
            ) : (
              <span className="muted">No project folder</span>
            )}
            <button type="button" className="ghost-btn small" onClick={p.onChooseFolder}>Choose…</button>
          </div>
          <div className="project-options">
            {p.optionSlots.map((slot) => {
              const Option = slot.render;
              return <Option key={slot.id} cwd={p.cwd} isGit={isGit} options={p.options} setOption={p.setOption} />;
            })}
          </div>
        </div>

        {p.composer}

        {p.state.recent_projects.length > 0 && (
          <div className="recents">
            <span className="muted small">Recent</span>
            {p.state.recent_projects.map((path) => (
              <button key={path} type="button" className={`chip ${path === p.cwd ? "is-active" : ""}`} onClick={() => p.onPickRecent(path)} title={path}>
                {basename(path)}
              </button>
            ))}
          </div>
        )}

        {ready.length > 0 && (
          <div className="readiness" aria-label="Providers">
            {visibleProviders(p.state.providers).map((prov) => (
              <span key={prov.id} className={`ready-chip ${prov.available ? "is-ready" : ""}`} title={prov.available ? "Ready" : prov.setup_command}>
                <span className={`dot ${prov.available ? "dot-success" : "dot-idle"}`} aria-hidden />
                {providerName(prov.id)}
              </span>
            ))}
          </div>
        )}
      </div>
    </div>
  );
}
