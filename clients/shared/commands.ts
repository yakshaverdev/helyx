// Pure slash-command and skill autocomplete helpers shared by Desktop and Mobile.

export type SlashCommandSource = "builtin" | "skill" | "command" | "harness";

export interface SlashCommand {
  name: string;
  description: string;
  hint?: string;
  source: SlashCommandSource;
}

const MAX_SLASH_MATCHES = 50;
const VALID_SOURCES = new Set<SlashCommandSource>(["builtin", "skill", "command", "harness"]);

/**
 * Extracts the slash-command query when the draft is a single leading `/word`
 * with no whitespace yet (typing a space after the name closes the menu).
 */
export function slashQuery(draft: string): string | null {
  const match = /^\/([^\s]*)$/.exec(draft);
  return match ? match[1] : null;
}

/** Merges built-in and server-discovered slash commands, deduplicated by lowercase name. */
export function mergeSlashCommands(builtins: SlashCommand[], remote: SlashCommand[]): SlashCommand[] {
  const seen = new Set<string>();
  const out: SlashCommand[] = [];
  for (const item of [...builtins, ...remote]) {
    const key = item.name.toLowerCase();
    if (!key || seen.has(key)) continue;
    seen.add(key);
    out.push(item);
  }
  return out;
}

/** Ranks exact, then prefix, then substring matches on command names (case-insensitive), bounded for snappy UI. */
export function filterSlashCommands(commands: SlashCommand[], query: string): SlashCommand[] {
  const q = query.trim().toLowerCase();
  if (!q) return commands.slice(0, MAX_SLASH_MATCHES);
  const exact: SlashCommand[] = [];
  const prefix: SlashCommand[] = [];
  const contains: SlashCommand[] = [];
  for (const cmd of commands) {
    const name = cmd.name.toLowerCase();
    if (name === q) exact.push(cmd);
    else if (name.startsWith(q)) prefix.push(cmd);
    else if (name.includes(q)) contains.push(cmd);
  }
  return [...exact, ...prefix, ...contains].slice(0, MAX_SLASH_MATCHES);
}

/** Text placed in the composer when the user picks `cmd` from the `/` popover. */
export function applySlashCommand(cmd: SlashCommand): string {
  return `/${cmd.name} `;
}

/** Validates the `commands` array returned by the server's `commands.list` op. */
export function parseSlashCommands(raw: unknown): SlashCommand[] {
  if (!Array.isArray(raw)) return [];
  const out: SlashCommand[] = [];
  for (const item of raw) {
    if (!item || typeof item !== "object") continue;
    const rec = item as Record<string, unknown>;
    const name = typeof rec.name === "string" ? rec.name.trim().replace(/^\/+/, "") : "";
    if (!name || /\s/.test(name)) continue;
    const description = typeof rec.description === "string" ? rec.description : "";
    const hint = typeof rec.hint === "string" && rec.hint.trim() ? rec.hint.trim() : undefined;
    const source = VALID_SOURCES.has(rec.source as SlashCommandSource) ? (rec.source as SlashCommandSource) : "command";
    out.push(hint ? { name, description, hint, source } : { name, description, source });
  }
  return out;
}
