import type { PermissionMode, Provider } from "./types";

/** The test provider of the server; a user never picks it. */
const INTERNAL = new Set(["fake"]);

export function visibleProviders(providers: Provider[]): Provider[] {
  return providers.filter((p) => !INTERNAL.has(p.id));
}

export function readyProviders(providers: Provider[]): Provider[] {
  return visibleProviders(providers).filter((p) => p.available && p.models.length > 0);
}

/** A model ref is `provider/model`. */
export function modelRef(provider: string, model: string): string {
  return `${provider}/${model}`;
}

export function modelGroups(providers: Provider[]): { provider: Provider; refs: string[] }[] {
  return readyProviders(providers).map((provider) => ({
    provider,
    refs: provider.models.map((m) => modelRef(provider.id, m)),
  }));
}

/** The preferred model when ready, else the first ready one. */
export function defaultModel(providers: Provider[], preferred?: string | null): string | null {
  const refs = modelGroups(providers).flatMap((g) => g.refs);
  if (preferred && refs.includes(preferred)) return preferred;
  return refs[0] ?? null;
}

export const PROVIDER_NAMES: Record<string, string> = {
  "claude-code": "Claude Code",
  codex: "Codex",
  opencode: "OpenCode Go",
  antigravity: "Antigravity",
  grok: "Grok Build",
  openai: "OpenAI",
  anthropic: "Anthropic",
  openrouter: "OpenRouter",
};

export function providerName(id: string): string {
  return PROVIDER_NAMES[id] ?? id;
}

export const PERMISSION_MODES: { id: PermissionMode; label: string; detail: string }[] = [
  { id: "supervised", label: "Supervised", detail: "Ask before every tool that changes anything" },
  { id: "auto_accept_edits", label: "Auto-accept edits", detail: "Take file edits, ask for the rest" },
  { id: "auto", label: "Auto", detail: "Let the harness decide" },
  { id: "full_access", label: "Full access", detail: "Ask nothing" },
];

export const DEFAULT_PERMISSION_MODE: PermissionMode = "auto_accept_edits";
