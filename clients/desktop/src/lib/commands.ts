// The slash commands of the composer that do not go to the model as a prompt,
// plus helpers for the composer `/` autocomplete popover.

import {
  applySlashCommand,
  filterSlashCommands,
  mergeSlashCommands,
  parseSlashCommands,
  slashQuery,
  type SlashCommand,
  type SlashCommandSource,
} from "../../../shared/commands";
import type { Bridge } from "./bridge";
import type { DesktopState, StartRequest, Thread } from "./types";

export { applySlashCommand, filterSlashCommands, mergeSlashCommands, parseSlashCommands, slashQuery };
export type { SlashCommand, SlashCommandSource };

export type ComposerCommand =
  | { kind: "message"; text: string }
  | { kind: "btw"; question: string }
  | { kind: "handoff"; goal: string };

export const BUILTIN_SLASH_COMMANDS: SlashCommand[] = [
  { name: "btw", description: "Ask a side question without interrupting the thread", hint: "<question>", source: "builtin" },
  { name: "handoff", description: "Draft a prompt to continue in a fresh thread", hint: "[goal]", source: "builtin" },
];

/** Reads `/btw <question>` and `/handoff [goal]`; any other text is a message. */
export function parseComposerCommand(input: string): ComposerCommand {
  const text = input.trim();
  const match = /^\/(btw|handoff)(?:\s+([\s\S]*))?$/i.exec(text);
  if (!match) return { kind: "message", text };
  const rest = (match[2] ?? "").trim();
  if (match[1].toLowerCase() === "btw") {
    return rest ? { kind: "btw", question: rest } : { kind: "message", text };
  }
  return { kind: "handoff", goal: rest };
}

/** Resolves the folder context from the active thread, new-thread request, or workspace snapshot. */
export function commandScopeOf(state: DesktopState, thread: Thread | null, draftRequest: StartRequest): string | null {
  if (thread) {
    return state.workspaces.threads[thread.session]?.cwd ?? (thread.project ? state.workspaces.projects[thread.project]?.path ?? null : null);
  }
  if (draftRequest.cwd) return draftRequest.cwd;
  if (draftRequest.project) return state.workspaces.projects[draftRequest.project]?.path ?? null;
  if (state.workspaces.initial) return state.workspaces.projects[state.workspaces.initial]?.path ?? null;
  return null;
}

/** Fetches server-discovered slash commands and skills for `(scope, provider)`. */
export async function fetchSlashCommands(bridge: Bridge, scope: string | null, provider: string | null): Promise<SlashCommand[]> {
  const params: Record<string, unknown> = {};
  if (scope) params.cwd = scope;
  if (provider) params.provider = provider;
  try {
    const res = await bridge.invoke<{ commands?: unknown }>("commands.list", params, { timeoutMs: 8_000 });
    return parseSlashCommands(res?.commands);
  } catch {
    return [];
  }
}

/** Pastes at or over this many bytes go to a file, not into the composer. */
export const LARGE_PASTE_BYTES = 32 * 1024;

export function isLargePaste(text: string): boolean {
  return new TextEncoder().encode(text).length >= LARGE_PASTE_BYTES;
}
