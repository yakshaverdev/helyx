// Shared declarative plugin configuration schema and secret-safety helpers
// used by both Desktop and Mobile settings UIs (#1175). Pure TypeScript with
// zero platform dependencies.

export const PLUGIN_FIELD_TYPES = [
  "secret",
  "account",
  "folder",
  "model",
  "schedule",
  "toggle",
  "select",
  "text",
] as const;

export type PluginFieldType = (typeof PLUGIN_FIELD_TYPES)[number];

export interface PluginFieldOption {
  value: string;
  label: string;
  detail?: string;
}

export interface PluginConfigField {
  key: string;
  type: PluginFieldType;
  label: string;
  help?: string;
  helpUrl?: string;
  required?: boolean;
  advanced?: boolean;
  placeholder?: string;
  default?: string | boolean;
  options?: PluginFieldOption[];
}

export interface PluginStatus {
  ok: boolean;
  proof: string;
}

export interface PluginDescriptor {
  id: string;
  name: string;
  description: string;
  /** Maintainer or origin badge: e.g. `"Helyx"`, `"Community"`, `"tap:acme/tools"`. */
  source?: string;
  enabled: boolean;
  /** Plain-language access scopes requested by this plugin (e.g. `"Read calendar events"`). */
  access?: string[];
  /** Screens, schedules, or automations that rely on this plugin (for removal warning). */
  dependents?: string[];
  configSchema?: PluginConfigField[];
  /** Non-secret configuration values only. Secret fields are write-only. */
  values?: Record<string, string | boolean>;
  /** Keys of secret fields that already have a stored secret on the server/host. */
  configuredSecrets?: string[];
  status?: PluginStatus | null;
}

export interface RegistryPlugin {
  id: string;
  name: string;
  description: string;
  /** Outcome / job-to-be-done category, e.g. `"Calendar"`, `"Voice"`, `"Notes"`. */
  job: string;
  source: string;
  access?: string[];
  installed?: boolean;
}

export interface RevisionEntry {
  id: string;
  summary: string;
  at: number;
  source?: string;
}

export function isSecretField(field: Pick<PluginConfigField, "type">): boolean {
  return field.type === "secret";
}

const SECRET_KEY_RE = /(?:^|_)(?:secret|token|password|passwd|api_?key|private_?key)(?:$|_)/i;

/**
 * Strips every field whose schema type is `"secret"` (and any key matching
 * secret naming conventions when no schema is supplied) so secrets are never
 * persisted into plain-text prefs or included in agent prompts/transcripts.
 */
export function stripSecrets(
  schema: readonly PluginConfigField[] | undefined,
  values: Record<string, string | boolean>,
): Record<string, string | boolean> {
  const hasSchema = Array.isArray(schema) && schema.length > 0;
  const secretKeys = new Set((schema ?? []).filter(isSecretField).map((f) => f.key));
  const clean: Record<string, string | boolean> = {};
  for (const [key, value] of Object.entries(values)) {
    if (secretKeys.has(key)) continue;
    if (!hasSchema && SECRET_KEY_RE.test(key)) continue;
    clean[key] = value;
  }
  return clean;
}

/** Splits schema fields into primary (always shown) and advanced (collapsed under "More options"). */
export function partitionConfigFields(schema: readonly PluginConfigField[] = []): {
  primary: PluginConfigField[];
  advanced: PluginConfigField[];
} {
  const primary: PluginConfigField[] = [];
  const advanced: PluginConfigField[] = [];
  for (const field of schema) {
    if (field.advanced && !field.required) advanced.push(field);
    else primary.push(field);
  }
  return { primary, advanced };
}

/** Returns labels of required fields that are still missing a value or configured secret. */
export function missingRequiredFields(plugin: PluginDescriptor): string[] {
  const missing: string[] = [];
  const configured = new Set(plugin.configuredSecrets ?? []);
  const values = plugin.values ?? {};
  for (const field of plugin.configSchema ?? []) {
    if (!field.required) continue;
    if (field.type === "secret") {
      if (!configured.has(field.key)) missing.push(field.label);
      continue;
    }
    if (field.type === "toggle") continue;
    const raw = values[field.key] ?? field.default;
    if (typeof raw !== "string" || raw.trim() === "") missing.push(field.label);
  }
  return missing;
}

/** Plain-language removal warning naming dependent screens or schedules. */
export function removalWarning(plugin: Pick<PluginDescriptor, "name" | "dependents">): string {
  const deps = (plugin.dependents ?? []).filter(Boolean);
  if (deps.length === 0) {
    return `Remove ${plugin.name}? You can reinstall it later.`;
  }
  const list = deps.length === 1 ? deps[0] : `${deps.slice(0, -1).join(", ")} and ${deps[deps.length - 1]}`;
  return `${list} ${deps.length === 1 ? "uses" : "use"} ${plugin.name}. Removing it may leave ${deps.length === 1 ? "that part" : "those parts"} empty until updated.`;
}

/** Filters registry plugins by outcome/job, name, description, or source tap. */
export function filterRegistryPlugins(plugins: readonly RegistryPlugin[], query: string): RegistryPlugin[] {
  const q = query.trim().toLowerCase();
  if (!q) return [...plugins];
  const terms = q.split(/\s+/).filter(Boolean);
  return plugins.filter((p) => {
    const haystack = `${p.job} ${p.name} ${p.description} ${p.source} ${p.id}`.toLowerCase();
    return terms.every((t) => haystack.includes(t));
  });
}

/** Parses a server `plugins.list` / `plugins.search` payload safely into descriptors. */
export function parsePluginDescriptors(raw: unknown): PluginDescriptor[] {
  if (!Array.isArray(raw)) return [];
  const validTypes = new Set<string>(PLUGIN_FIELD_TYPES);
  const out: PluginDescriptor[] = [];
  for (const item of raw) {
    if (!item || typeof item !== "object") continue;
    const p = item as Record<string, unknown>;
    if (typeof p.id !== "string" || typeof p.name !== "string") continue;
    const schema: PluginConfigField[] = [];
    if (Array.isArray(p.config_schema ?? p.configSchema)) {
      for (const f of (p.config_schema ?? p.configSchema) as unknown[]) {
        if (!f || typeof f !== "object") continue;
        const rec = f as Record<string, unknown>;
        if (typeof rec.key !== "string" || typeof rec.label !== "string" || typeof rec.type !== "string") continue;
        if (!validTypes.has(rec.type)) continue;
        schema.push({
          key: rec.key,
          type: rec.type as PluginFieldType,
          label: rec.label,
          help: typeof rec.help === "string" ? rec.help : undefined,
          helpUrl: typeof (rec.help_url ?? rec.helpUrl) === "string" ? String(rec.help_url ?? rec.helpUrl) : undefined,
          required: Boolean(rec.required),
          advanced: Boolean(rec.advanced),
          placeholder: typeof rec.placeholder === "string" ? rec.placeholder : undefined,
          default:
            typeof rec.default === "string" || typeof rec.default === "boolean" ? rec.default : undefined,
          options: Array.isArray(rec.options)
            ? (rec.options as unknown[])
                .filter((o): o is Record<string, unknown> => !!o && typeof o === "object")
                .filter((o) => typeof o.value === "string" && typeof o.label === "string")
                .map((o) => ({
                  value: String(o.value),
                  label: String(o.label),
                  detail: typeof o.detail === "string" ? o.detail : undefined,
                }))
            : undefined,
        });
      }
    }
    const rawValues = p.values && typeof p.values === "object" && !Array.isArray(p.values)
      ? (p.values as Record<string, unknown>)
      : {};
    const safeValues: Record<string, string | boolean> = {};
    for (const [k, v] of Object.entries(rawValues)) {
      if (typeof v === "string" || typeof v === "boolean") safeValues[k] = v;
    }
    const statusRaw = p.status && typeof p.status === "object" ? (p.status as Record<string, unknown>) : null;
    out.push({
      id: p.id,
      name: p.name,
      description: typeof p.description === "string" ? p.description : "",
      source: typeof p.source === "string" ? p.source : undefined,
      enabled: p.enabled !== false,
      access: Array.isArray(p.access) ? p.access.filter((x): x is string => typeof x === "string") : undefined,
      dependents: Array.isArray(p.dependents) ? p.dependents.filter((x): x is string => typeof x === "string") : undefined,
      configSchema: schema.length ? schema : undefined,
      // Always strip secret keys even if a misbehaving server echoes them.
      values: stripSecrets(schema, safeValues),
      configuredSecrets: Array.isArray(p.configured_secrets ?? p.configuredSecrets)
        ? ((p.configured_secrets ?? p.configuredSecrets) as unknown[]).filter((x): x is string => typeof x === "string")
        : undefined,
      status:
        statusRaw && typeof statusRaw.ok === "boolean" && typeof statusRaw.proof === "string"
          ? { ok: statusRaw.ok, proof: statusRaw.proof }
          : null,
    });
  }
  return out;
}
