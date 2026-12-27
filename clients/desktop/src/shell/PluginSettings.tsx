// Declarative Plugin Settings: installed plugins (toggle, auto-generated typed
// config form, inline test proof, remove with blast-radius warning) plus
// outcome-led search/install over configured registries and taps (#1175).
//
// Secret fields render exclusively as masked inputs and write only through the
// dedicated `plugins.set_secret` op — never into plain-text prefs or chat.

import { useEffect, useState } from "react";
import {
  filterRegistryPlugins,
  missingRequiredFields,
  parsePluginDescriptors,
  partitionConfigFields,
  removalWarning,
  stripSecrets,
  type PluginConfigField,
  type PluginDescriptor,
  type RegistryPlugin,
} from "../../../shared/pluginConfig";
import type { Bridge } from "../lib/bridge";
import type { ModelEntry } from "../lib/models";

interface PluginSettingsProps {
  bridge: Bridge;
  catalog: ModelEntry[];
  /** Product-declared plugins shown alongside server-reported plugins. */
  initialPlugins?: PluginDescriptor[];
  /** Optional static/preloaded registry catalog (merged with server `plugins.search`). */
  initialRegistry?: RegistryPlugin[];
  toast: (message: string) => void;
}

function isUnsupportedPluginOp(error: unknown): boolean {
  const msg = error instanceof Error ? error.message : String(error ?? "");
  return /unknown_op|not_implemented|not implemented|unsupported/i.test(msg);
}

export function PluginSettings({
  bridge,
  catalog,
  initialPlugins = [],
  initialRegistry = [],
  toast,
}: PluginSettingsProps) {
  const [plugins, setPlugins] = useState<PluginDescriptor[]>(initialPlugins);
  const [registry, setRegistry] = useState<RegistryPlugin[]>(initialRegistry);
  const [search, setSearch] = useState("");
  const [expanded, setExpanded] = useState<Record<string, boolean>>({});
  const [showAdvanced, setShowAdvanced] = useState<Record<string, boolean>>({});
  const [secretDrafts, setSecretDrafts] = useState<Record<string, string>>({});
  const [confirmRemove, setConfirmRemove] = useState<string | null>(null);
  const [busyId, setBusyId] = useState<string | null>(null);

  // Merge product-declared plugins when products change without discarding live state.
  useEffect(() => {
    setPlugins((prev) => {
      if (prev.length === 0) return initialPlugins;
      const byId = new Map(prev.map((p) => [p.id, p]));
      let changed = false;
      for (const p of initialPlugins) {
        if (!byId.has(p.id)) {
          byId.set(p.id, p);
          changed = true;
        }
      }
      return changed ? [...byId.values()] : prev;
    });
  }, [initialPlugins]);

  // Query server for live plugins & registry catalog if the server supports it.
  useEffect(() => {
    let live = true;
    bridge
      .invoke<{ plugins?: unknown[]; registry?: unknown[] }>("plugins.list", {})
      .then((res) => {
        if (!live) return;
        const remote = parsePluginDescriptors(res?.plugins);
        if (remote.length > 0) {
          const byId = new Map(initialPlugins.map((p) => [p.id, p]));
          for (const p of remote) byId.set(p.id, p);
          setPlugins([...byId.values()]);
        }
        if (Array.isArray(res?.registry)) {
          const parsed = (res.registry as unknown[])
            .filter((r): r is Record<string, unknown> => !!r && typeof r === "object")
            .filter((r) => typeof r.id === "string" && typeof r.name === "string")
            .map((r) => ({
              id: String(r.id),
              name: String(r.name),
              description: typeof r.description === "string" ? r.description : "",
              job: typeof r.job === "string" ? r.job : "General",
              source: typeof r.source === "string" ? r.source : "Helyx",
              access: Array.isArray(r.access) ? r.access.filter((x): x is string => typeof x === "string") : undefined,
              installed: Boolean(r.installed),
            }));
          if (parsed.length > 0) setRegistry(parsed);
        }
      })
      .catch(() => {
        // Older servers without `plugins.list` stay on declared plugins cleanly.
      });
    return () => {
      live = false;
    };
  }, [bridge, initialPlugins]);

  const updatePlugin = (id: string, patch: (p: PluginDescriptor) => PluginDescriptor) => {
    setPlugins((list) => list.map((p) => (p.id === id ? patch(p) : p)));
  };

  const toggleEnabled = async (plugin: PluginDescriptor) => {
    const enabled = !plugin.enabled;
    updatePlugin(plugin.id, (p) => ({ ...p, enabled }));
    try {
      await bridge.invoke("plugins.configure", { id: plugin.id, enabled });
    } catch (e) {
      if (!isUnsupportedPluginOp(e)) {
        updatePlugin(plugin.id, (p) => ({ ...p, enabled: !enabled }));
        toast(e instanceof Error ? e.message : String(e));
      }
    }
  };

  const setFieldValue = async (plugin: PluginDescriptor, field: PluginConfigField, value: string | boolean) => {
    if (field.type === "secret") return; // Secrets only flow through `saveSecret`.
    const previous = plugin.values;
    const nextValues = stripSecrets(plugin.configSchema, { ...(previous ?? {}), [field.key]: value });
    updatePlugin(plugin.id, (p) => ({ ...p, values: nextValues }));
    try {
      await bridge.invoke("plugins.configure", { id: plugin.id, values: nextValues });
    } catch (e) {
      if (!isUnsupportedPluginOp(e)) {
        updatePlugin(plugin.id, (p) => ({ ...p, values: previous }));
        toast(e instanceof Error ? e.message : String(e));
      }
    }
  };

  const saveSecret = async (plugin: PluginDescriptor, field: PluginConfigField) => {
    const draftKey = `${plugin.id}:${field.key}`;
    const value = (secretDrafts[draftKey] ?? "").trim();
    if (!value) return;
    setBusyId(draftKey);
    try {
      await bridge.invoke("plugins.set_secret", { id: plugin.id, key: field.key, value });
      setSecretDrafts((d) => ({ ...d, [draftKey]: "" }));
      updatePlugin(plugin.id, (p) => ({
        ...p,
        configuredSecrets: [...new Set([...(p.configuredSecrets ?? []), field.key])],
      }));
      toast(`${field.label} saved securely`);
    } catch (e) {
      toast(e instanceof Error ? e.message : String(e));
    } finally {
      setBusyId(null);
    }
  };

  const testConnection = async (plugin: PluginDescriptor) => {
    setBusyId(`test:${plugin.id}`);
    try {
      const res = await bridge.invoke<{ ok?: boolean; proof?: string }>("plugins.test", { id: plugin.id });
      const status = {
        ok: res?.ok !== false,
        proof: typeof res?.proof === "string" ? res.proof : "Connected",
      };
      updatePlugin(plugin.id, (p) => ({ ...p, status }));
    } catch (e) {
      updatePlugin(plugin.id, (p) => ({
        ...p,
        status: { ok: false, proof: e instanceof Error ? e.message : String(e) },
      }));
    } finally {
      setBusyId(null);
    }
  };

  const removePlugin = async (plugin: PluginDescriptor) => {
    setBusyId(`rm:${plugin.id}`);
    try {
      await bridge.invoke("plugins.remove", { id: plugin.id });
      setPlugins((list) => list.filter((p) => p.id !== plugin.id));
      setConfirmRemove(null);
      toast(`Removed ${plugin.name}`);
    } catch (e) {
      if (isUnsupportedPluginOp(e)) {
        setPlugins((list) => list.filter((p) => p.id !== plugin.id));
        setConfirmRemove(null);
        toast(`Removed ${plugin.name}`);
      } else {
        toast(e instanceof Error ? e.message : String(e));
      }
    } finally {
      setBusyId(null);
    }
  };

  const installFromRegistry = async (entry: RegistryPlugin) => {
    setBusyId(`add:${entry.id}`);
    const applyInstall = () => {
      setPlugins((list) =>
        list.some((p) => p.id === entry.id)
          ? list
          : [
              ...list,
              {
                id: entry.id,
                name: entry.name,
                description: entry.description,
                source: entry.source,
                enabled: true,
                access: entry.access,
              },
            ],
      );
      setRegistry((list) => list.map((r) => (r.id === entry.id ? { ...r, installed: true } : r)));
      toast(`Installed ${entry.name}`);
    };
    try {
      await bridge.invoke("plugins.install", { id: entry.id, source: entry.source });
      applyInstall();
    } catch (e) {
      if (isUnsupportedPluginOp(e)) applyInstall();
      else toast(e instanceof Error ? e.message : String(e));
    } finally {
      setBusyId(null);
    }
  };

  const installedIds = new Set(plugins.map((p) => p.id));
  const matches = filterRegistryPlugins(
    registry.filter((r) => !installedIds.has(r.id) && !r.installed),
    search,
  );

  return (
    <div className="plg-panel">
      <h3 className="s-sub">Installed</h3>
      {plugins.length === 0 ? (
        <p className="ss">No optional plugins installed yet. Add one below or ask the app builder.</p>
      ) : (
        plugins.map((plugin) => {
          const isOpen = !!expanded[plugin.id];
          const { primary, advanced } = partitionConfigFields(plugin.configSchema);
          const missing = missingRequiredFields(plugin);
          const hasConfig = primary.length > 0 || advanced.length > 0;
          const confirming = confirmRemove === plugin.id;

          return (
            <div key={plugin.id} className="plg-card">
              <div className="srow">
                <div>
                  <div className="st">
                    {plugin.name}
                    {plugin.source && <span className="plg-src">{plugin.source}</span>}
                  </div>
                  <div className="ss">{plugin.description}</div>
                  {plugin.access && plugin.access.length > 0 && (
                    <div className="plg-meta">Access: {plugin.access.join(" · ")}</div>
                  )}
                  {plugin.status && (
                    <div className={`plg-proof ${plugin.status.ok ? "ok" : "bad"}`}>{plugin.status.proof}</div>
                  )}
                  {missing.length > 0 && plugin.enabled && (
                    <div className="plg-meta">Needs setup: {missing.join(", ")}</div>
                  )}
                </div>
                <div className="plg-acts">
                  {hasConfig && (
                    <button
                      type="button"
                      className="btn quiet"
                      aria-expanded={isOpen}
                      onClick={() => setExpanded((e) => ({ ...e, [plugin.id]: !isOpen }))}
                    >
                      {isOpen ? "Hide" : "Configure"}
                    </button>
                  )}
                  <button
                    type="button"
                    className="sw"
                    role="switch"
                    aria-checked={plugin.enabled}
                    aria-label={`Enable ${plugin.name}`}
                    onClick={() => void toggleEnabled(plugin)}
                  />
                </div>
              </div>

              {isOpen && hasConfig && (
                <div className="plg-form">
                  {primary.map((field) => (
                    <FieldRow
                      key={field.key}
                      plugin={plugin}
                      field={field}
                      catalog={catalog}
                      bridge={bridge}
                      secretDraft={secretDrafts[`${plugin.id}:${field.key}`] ?? ""}
                      onSecretDraft={(v) => setSecretDrafts((d) => ({ ...d, [`${plugin.id}:${field.key}`]: v }))}
                      onSaveSecret={() => void saveSecret(plugin, field)}
                      onChange={(v) => void setFieldValue(plugin, field, v)}
                      busy={busyId === `${plugin.id}:${field.key}`}
                    />
                  ))}
                  {advanced.length > 0 && (
                    <>
                      <button
                        type="button"
                        className="plg-more"
                        aria-expanded={!!showAdvanced[plugin.id]}
                        onClick={() => setShowAdvanced((s) => ({ ...s, [plugin.id]: !s[plugin.id] }))}
                      >
                        {showAdvanced[plugin.id] ? "Fewer options" : "More options"}
                      </button>
                      {showAdvanced[plugin.id] &&
                        advanced.map((field) => (
                          <FieldRow
                            key={field.key}
                            plugin={plugin}
                            field={field}
                            catalog={catalog}
                            bridge={bridge}
                            secretDraft={secretDrafts[`${plugin.id}:${field.key}`] ?? ""}
                            onSecretDraft={(v) => setSecretDrafts((d) => ({ ...d, [`${plugin.id}:${field.key}`]: v }))}
                            onSaveSecret={() => void saveSecret(plugin, field)}
                            onChange={(v) => void setFieldValue(plugin, field, v)}
                            busy={busyId === `${plugin.id}:${field.key}`}
                          />
                        ))}
                    </>
                  )}
                  <div className="plg-foot">
                    <button
                      type="button"
                      className="btn quiet"
                      disabled={busyId === `test:${plugin.id}`}
                      onClick={() => void testConnection(plugin)}
                    >
                      {busyId === `test:${plugin.id}` ? "Testing…" : "Test connection"}
                    </button>
                    {!confirming && (
                      <button type="button" className="btn quiet" onClick={() => setConfirmRemove(plugin.id)}>
                        Remove
                      </button>
                    )}
                  </div>
                </div>
              )}

              {!isOpen && !confirming && (
                <div className="plg-foot">
                  <button type="button" className="btn quiet" onClick={() => setConfirmRemove(plugin.id)}>
                    Remove
                  </button>
                </div>
              )}

              {confirming && (
                <div className="plg-warn" role="alert">
                  <p>{removalWarning(plugin)}</p>
                  <div className="plg-acts">
                    <button
                      type="button"
                      className="btn ink"
                      disabled={busyId === `rm:${plugin.id}`}
                      onClick={() => void removePlugin(plugin)}
                    >
                      Remove {plugin.name}
                    </button>
                    <button type="button" className="btn quiet" onClick={() => setConfirmRemove(null)}>
                      Cancel
                    </button>
                  </div>
                </div>
              )}
            </div>
          );
        })
      )}

      <h3 className="s-sub">Browse registry &amp; taps</h3>
      <input
        className="sinput plg-search"
        type="search"
        value={search}
        onChange={(e) => setSearch(e.target.value)}
        placeholder="Search by outcome or plugin (e.g. calendar, voice, notes)"
        aria-label="Search plugins"
        spellCheck={false}
      />
      {matches.length === 0 ? (
        <p className="ss">
          {registry.length === 0
            ? "Connect a registry or custom tap to browse community plugins."
            : `No plugin matches “${search.trim()}”.`}
        </p>
      ) : (
        matches.map((entry) => (
          <div key={entry.id} className="srow">
            <div>
              <div className="st">
                {entry.name} <span className="plg-src">{entry.job} · {entry.source}</span>
              </div>
              <div className="ss">{entry.description}</div>
              {entry.access && entry.access.length > 0 && (
                <div className="plg-meta">Access: {entry.access.join(" · ")}</div>
              )}
            </div>
            <button
              type="button"
              className="btn quiet"
              disabled={busyId === `add:${entry.id}`}
              onClick={() => void installFromRegistry(entry)}
            >
              {busyId === `add:${entry.id}` ? "Installing…" : "Install"}
            </button>
          </div>
        ))
      )}
    </div>
  );
}

function FieldRow({
  plugin,
  field,
  catalog,
  bridge,
  secretDraft,
  onSecretDraft,
  onSaveSecret,
  onChange,
  busy,
}: {
  plugin: PluginDescriptor;
  field: PluginConfigField;
  catalog: ModelEntry[];
  bridge: Bridge;
  secretDraft: string;
  onSecretDraft: (v: string) => void;
  onSaveSecret: () => void;
  onChange: (v: string | boolean) => void;
  busy: boolean;
}) {
  const current = plugin.values?.[field.key] ?? field.default ?? "";
  const isStoredSecret = field.type === "secret" && (plugin.configuredSecrets ?? []).includes(field.key);

  return (
    <div className="plg-field">
      <div className="plg-field-head">
        <label className="st" htmlFor={`plg-${plugin.id}-${field.key}`}>
          {field.label}
          {field.required && <span className="plg-req"> *</span>}
        </label>
        {field.help && <div className="ss">{field.help}</div>}
      </div>
      <div className="plg-field-ctrl">
        {field.type === "secret" && (
          <div className="plg-inline">
            <input
              id={`plg-${plugin.id}-${field.key}`}
              className="sinput"
              type="password"
              autoComplete="off"
              spellCheck={false}
              placeholder={isStoredSecret ? "Stored securely — paste to replace" : field.placeholder ?? "Paste secret"}
              value={secretDraft}
              onChange={(e) => onSecretDraft(e.target.value)}
            />
            <button type="button" className="btn quiet" disabled={!secretDraft.trim() || busy} onClick={onSaveSecret}>
              {busy ? "Saving…" : "Save"}
            </button>
          </div>
        )}
        {field.type === "toggle" && (
          <button
            id={`plg-${plugin.id}-${field.key}`}
            type="button"
            className="sw"
            role="switch"
            aria-checked={Boolean(current)}
            aria-label={field.label}
            onClick={() => onChange(!current)}
          />
        )}
        {field.type === "text" && (
          <input
            id={`plg-${plugin.id}-${field.key}`}
            className="sinput"
            type="text"
            spellCheck={false}
            placeholder={field.placeholder}
            value={String(current)}
            onChange={(e) => onChange(e.target.value)}
          />
        )}
        {field.type === "schedule" && (
          <input
            id={`plg-${plugin.id}-${field.key}`}
            className="sinput mono"
            type="text"
            spellCheck={false}
            placeholder={field.placeholder ?? "Weekdays 09:00"}
            value={String(current)}
            onChange={(e) => onChange(e.target.value)}
          />
        )}
        {field.type === "folder" && (
          <div className="plg-inline">
            <input
              id={`plg-${plugin.id}-${field.key}`}
              className="sinput mono"
              type="text"
              spellCheck={false}
              placeholder={field.placeholder ?? "/path/to/folder"}
              value={String(current)}
              onChange={(e) => onChange(e.target.value)}
            />
            <button
              type="button"
              className="btn quiet"
              onClick={() => void bridge.pickFolder(String(current) || null).then((p) => p && onChange(p), () => {})}
            >
              Choose…
            </button>
          </div>
        )}
        {field.type === "account" && (
          <button
            id={`plg-${plugin.id}-${field.key}`}
            type="button"
            className="btn quiet"
            onClick={() => onChange(String(current) ? "" : "connected")}
          >
            {String(current) ? `Connected (${String(current)})` : "Connect account"}
          </button>
        )}
        {field.type === "select" && (
          <select
            id={`plg-${plugin.id}-${field.key}`}
            className="sinput"
            value={String(current)}
            onChange={(e) => onChange(e.target.value)}
          >
            {(field.options ?? []).map((o) => (
              <option key={o.value} value={o.value}>
                {o.label}
              </option>
            ))}
          </select>
        )}
        {field.type === "model" && (
          <select
            id={`plg-${plugin.id}-${field.key}`}
            className="sinput"
            value={String(current)}
            onChange={(e) => onChange(e.target.value)}
          >
            <option value="">Default model</option>
            {catalog.filter((m) => !m.legacy).map((m) => (
              <option key={m.ref} value={m.ref}>
                {m.name}
              </option>
            ))}
          </select>
        )}
      </div>
    </div>
  );
}
