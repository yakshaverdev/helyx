// Declarative Plugin Settings: installed plugins (toggle, auto-generated typed
// config form, inline test proof, remove with blast-radius warning) plus
// outcome-led search/install over configured registries and taps (#1175).
//
// Secret fields render exclusively as masked inputs and write only through the
// dedicated `plugins.set_secret` op — never into plain-text prefs or chat.

import { useEffect, useRef, useState } from "react";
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
import { InvokeError } from "../lib/invoke";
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

const UNAVAILABLE_MSG = "Plugin management is not available on this server.";

function isUnknownPluginOp(error: unknown): boolean {
  if (error instanceof InvokeError && error.code === "unknown_op") return true;
  const msg = error instanceof Error ? error.message : String(error ?? "");
  return /unknown_op|unknown operation|not_implemented|not implemented|unsupported/i.test(msg);
}

export function PluginSettings({
  bridge,
  catalog,
  initialPlugins,
  initialRegistry,
  toast,
}: PluginSettingsProps) {
  const initialPluginsRef = useRef<PluginDescriptor[]>(initialPlugins ?? []);
  initialPluginsRef.current = initialPlugins ?? [];
  const removedIdsRef = useRef(new Set<string>());
  const writeSeqRef = useRef(new Map<string, number>());
  const confirmedValuesRef = useRef(
    new Map<string, Record<string, string | boolean>>(
      (initialPlugins ?? []).map((p) => [p.id, { ...(p.values ?? {}) }]),
    ),
  );

  const [plugins, setPlugins] = useState<PluginDescriptor[]>(() => initialPlugins ?? []);
  const [registry, setRegistry] = useState<RegistryPlugin[]>(() => initialRegistry ?? []);
  const [serverSupported, setServerSupported] = useState(true);
  const [search, setSearch] = useState("");
  const [expanded, setExpanded] = useState<Record<string, boolean>>({});
  const [showAdvanced, setShowAdvanced] = useState<Record<string, boolean>>({});
  const [fieldDrafts, setFieldDrafts] = useState<Record<string, string>>({});
  const [secretDrafts, setSecretDrafts] = useState<Record<string, string>>({});
  const [confirmRemove, setConfirmRemove] = useState<string | null>(null);
  const [busyId, setBusyId] = useState<string | null>(null);

  const pluginsRef = useRef(plugins);
  pluginsRef.current = plugins;
  const fieldDraftsRef = useRef(fieldDrafts);
  fieldDraftsRef.current = fieldDrafts;
  const serverSupportedRef = useRef(serverSupported);
  serverSupportedRef.current = serverSupported;

  // Flush any dirty text/schedule/folder drafts when Settings closes (e.g. Escape)
  // so typed edits are not silently discarded when inputs unmount before blur.
  useEffect(() => {
    return () => {
      if (!serverSupportedRef.current) return;
      const drafts = fieldDraftsRef.current;
      const byPlugin = new Map<string, Record<string, string>>();
      for (const [compound, val] of Object.entries(drafts)) {
        const idx = compound.indexOf(":");
        if (idx <= 0) continue;
        const pluginId = compound.slice(0, idx);
        const fieldKey = compound.slice(idx + 1);
        const plugin = pluginsRef.current.find((p) => p.id === pluginId);
        if (!plugin) continue;
        const field = plugin.configSchema?.find((f) => f.key === fieldKey);
        if (!field || field.type === "secret") continue;
        const stored = String(plugin.values?.[fieldKey] ?? field.default ?? "");
        if (val === stored) continue;
        const patch = byPlugin.get(pluginId) ?? {};
        patch[fieldKey] = val;
        byPlugin.set(pluginId, patch);
      }
      for (const [pluginId, patch] of byPlugin) {
        const plugin = pluginsRef.current.find((p) => p.id === pluginId);
        if (!plugin) continue;
        const nextValues = stripSecrets(plugin.configSchema, { ...(plugin.values ?? {}), ...patch });
        void bridge.invoke("plugins.configure", { id: pluginId, values: nextValues }).catch(() => {});
      }
    };
  }, [bridge]);

  // Merge newly declared product plugins without re-adding plugins removed in this session.
  useEffect(() => {
    const declared = initialPlugins ?? [];
    if (declared.length === 0) return;
    setPlugins((prev) => {
      const byId = new Map(prev.map((p) => [p.id, p]));
      let changed = false;
      for (const p of declared) {
        if (!byId.has(p.id) && !removedIdsRef.current.has(p.id)) {
          byId.set(p.id, p);
          changed = true;
        }
      }
      return changed ? [...byId.values()] : prev;
    });
  }, [initialPlugins]);

  // Query server once per mount/bridge for live plugins & registry catalog.
  useEffect(() => {
    let live = true;
    bridge
      .invoke<{ plugins?: unknown[]; registry?: unknown[] }>("plugins.list", {})
      .then((res) => {
        if (!live) return;
        setServerSupported(true);
        const remote = parsePluginDescriptors(res?.plugins);
        if (remote.length > 0) {
          const byId = new Map(
            initialPluginsRef.current
              .filter((p) => !removedIdsRef.current.has(p.id))
              .map((p) => [p.id, p]),
          );
          for (const p of remote) {
            byId.set(p.id, p);
            confirmedValuesRef.current.set(p.id, { ...(p.values ?? {}) });
          }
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
      .catch((err) => {
        if (!live) return;
        if (isUnknownPluginOp(err)) setServerSupported(false);
      });
    return () => {
      live = false;
    };
  }, [bridge]);

  const updatePlugin = (id: string, patch: (p: PluginDescriptor) => PluginDescriptor) => {
    setPlugins((list) => list.map((p) => (p.id === id ? patch(p) : p)));
  };

  const nextWriteSeq = (key: string): number => {
    const seq = (writeSeqRef.current.get(key) ?? 0) + 1;
    writeSeqRef.current.set(key, seq);
    return seq;
  };

  const clearDraft = (compoundKey: string) => {
    setFieldDrafts((d) => {
      if (!(compoundKey in d)) return d;
      const next = { ...d };
      delete next[compoundKey];
      return next;
    });
  };

  const toggleEnabled = async (plugin: PluginDescriptor) => {
    const enabled = !plugin.enabled;
    const seqKey = `${plugin.id}:enabled`;
    const seq = nextWriteSeq(seqKey);
    updatePlugin(plugin.id, (p) => ({ ...p, enabled }));
    try {
      await bridge.invoke("plugins.configure", { id: plugin.id, enabled });
    } catch (e) {
      if (writeSeqRef.current.get(seqKey) === seq) {
        updatePlugin(plugin.id, (p) => ({ ...p, enabled: !enabled }));
      }
      if (isUnknownPluginOp(e)) {
        setServerSupported(false);
        toast(UNAVAILABLE_MSG);
      } else {
        toast(e instanceof Error ? e.message : String(e));
      }
    }
  };

  const saveFieldValue = async (plugin: PluginDescriptor, field: PluginConfigField, value: string | boolean) => {
    if (field.type === "secret") return; // Secrets only flow through `saveSecret`.
    const compoundKey = `${plugin.id}:${field.key}`;
    clearDraft(compoundKey);
    const latest = pluginsRef.current.find((p) => p.id === plugin.id) ?? plugin;
    if (!confirmedValuesRef.current.has(plugin.id)) {
      confirmedValuesRef.current.set(plugin.id, { ...(latest.values ?? {}) });
    }
    const seqKey = `${plugin.id}:field:${field.key}`;
    const seq = nextWriteSeq(seqKey);
    const nextValues = stripSecrets(latest.configSchema, { ...(latest.values ?? {}), [field.key]: value });
    updatePlugin(plugin.id, (p) => ({
      ...p,
      values: stripSecrets(p.configSchema, { ...(p.values ?? {}), [field.key]: value }),
    }));
    try {
      await bridge.invoke("plugins.configure", { id: plugin.id, values: nextValues });
      const confirmed = { ...(confirmedValuesRef.current.get(plugin.id) ?? {}) };
      confirmed[field.key] = value;
      confirmedValuesRef.current.set(plugin.id, confirmed);
    } catch (e) {
      if (writeSeqRef.current.get(seqKey) === seq) {
        const confirmed = confirmedValuesRef.current.get(plugin.id) ?? {};
        const hasConfirmed = field.key in confirmed;
        const confirmedValue = confirmed[field.key];
        updatePlugin(plugin.id, (p) => {
          const restored = { ...(p.values ?? {}) };
          if (hasConfirmed && confirmedValue !== undefined) restored[field.key] = confirmedValue;
          else delete restored[field.key];
          return { ...p, values: restored };
        });
      }
      if (isUnknownPluginOp(e)) {
        setServerSupported(false);
        toast(UNAVAILABLE_MSG);
      } else {
        toast(e instanceof Error ? e.message : String(e));
      }
    }
  };

  const connectAccount = async (plugin: PluginDescriptor, field: PluginConfigField) => {
    const draftKey = `${plugin.id}:${field.key}`;
    setBusyId(draftKey);
    try {
      const res = await bridge.invoke<{ account?: string }>("plugins.connect_account", {
        id: plugin.id,
        key: field.key,
      });
      const account = typeof res?.account === "string" && res.account.trim() ? res.account.trim() : null;
      if (!account) {
        toast("Account sign-in did not return an account identity.");
        return;
      }
      // Merge into current `p.values` so concurrent edits to other fields are preserved.
      const confirmed = { ...(confirmedValuesRef.current.get(plugin.id) ?? {}) };
      confirmed[field.key] = account;
      confirmedValuesRef.current.set(plugin.id, confirmed);
      updatePlugin(plugin.id, (p) => ({
        ...p,
        values: stripSecrets(p.configSchema, { ...(p.values ?? {}), [field.key]: account }),
      }));
      toast(`Connected ${account}`);
    } catch (e) {
      if (isUnknownPluginOp(e)) {
        setServerSupported(false);
        toast("Account sign-in is not available on this server.");
      } else {
        toast(e instanceof Error ? e.message : String(e));
      }
    } finally {
      setBusyId(null);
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
      if (isUnknownPluginOp(e)) {
        setServerSupported(false);
        toast(UNAVAILABLE_MSG);
      } else {
        toast(e instanceof Error ? e.message : String(e));
      }
    } finally {
      setBusyId(null);
    }
  };

  const testConnection = async (plugin: PluginDescriptor) => {
    setBusyId(`test:${plugin.id}`);
    try {
      const res = await bridge.invoke<{ ok?: boolean; proof?: string }>("plugins.test", { id: plugin.id });
      const ok = res?.ok !== false;
      const proof =
        typeof res?.proof === "string" && res.proof.trim()
          ? res.proof
          : ok
            ? "Connected"
            : "Connection failed";
      updatePlugin(plugin.id, (p) => ({ ...p, status: { ok, proof } }));
    } catch (e) {
      const proof = isUnknownPluginOp(e) ? UNAVAILABLE_MSG : e instanceof Error ? e.message : String(e);
      if (isUnknownPluginOp(e)) setServerSupported(false);
      updatePlugin(plugin.id, (p) => ({ ...p, status: { ok: false, proof } }));
    } finally {
      setBusyId(null);
    }
  };

  const removePlugin = async (plugin: PluginDescriptor) => {
    setBusyId(`rm:${plugin.id}`);
    try {
      await bridge.invoke("plugins.remove", { id: plugin.id });
      removedIdsRef.current.add(plugin.id);
      confirmedValuesRef.current.delete(plugin.id);
      setPlugins((list) => list.filter((p) => p.id !== plugin.id));
      setExpanded((e) => {
        const next = { ...e };
        delete next[plugin.id];
        return next;
      });
      setRegistry((list) => list.map((r) => (r.id === plugin.id ? { ...r, installed: false } : r)));
      setConfirmRemove(null);
      toast(`Removed ${plugin.name}`);
    } catch (e) {
      if (isUnknownPluginOp(e)) {
        setServerSupported(false);
        toast(UNAVAILABLE_MSG);
      } else {
        toast(e instanceof Error ? e.message : String(e));
      }
    } finally {
      setBusyId(null);
    }
  };

  const installFromRegistry = async (entry: RegistryPlugin) => {
    setBusyId(`add:${entry.id}`);
    try {
      await bridge.invoke("plugins.install", { id: entry.id, source: entry.source });
      removedIdsRef.current.delete(entry.id);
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
    } catch (e) {
      if (isUnknownPluginOp(e)) {
        setServerSupported(false);
        toast(UNAVAILABLE_MSG);
      } else {
        toast(e instanceof Error ? e.message : String(e));
      }
    } finally {
      setBusyId(null);
    }
  };

  const installedIds = new Set(plugins.map((p) => p.id));
  const matches = filterRegistryPlugins(
    registry.filter((r) => !installedIds.has(r.id) && !r.installed),
    search,
  );

  const renderField = (plugin: PluginDescriptor, field: PluginConfigField) => {
    const compoundKey = `${plugin.id}:${field.key}`;
    const stored = String(plugin.values?.[field.key] ?? field.default ?? "");
    return (
      <FieldRow
        key={field.key}
        plugin={plugin}
        field={field}
        catalog={catalog}
        bridge={bridge}
        disabled={!serverSupported}
        draft={fieldDrafts[compoundKey]}
        onDraft={(v) => {
          if (v === stored) clearDraft(compoundKey);
          else setFieldDrafts((d) => ({ ...d, [compoundKey]: v }));
        }}
        onSaveDraft={(v) => void saveFieldValue(plugin, field, v)}
        secretDraft={secretDrafts[compoundKey] ?? ""}
        onSecretDraft={(v) => setSecretDrafts((d) => ({ ...d, [compoundKey]: v }))}
        onSaveSecret={() => void saveSecret(plugin, field)}
        onConnectAccount={() => void connectAccount(plugin, field)}
        onChange={(v) => void saveFieldValue(plugin, field, v)}
        busy={busyId === compoundKey}
      />
    );
  };

  return (
    <div className="plg-panel">
      {!serverSupported && (
        <p className="ss" role="status">
          {UNAVAILABLE_MSG}
        </p>
      )}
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
                    disabled={!serverSupported}
                    onClick={() => void toggleEnabled(plugin)}
                  />
                </div>
              </div>

              {isOpen && hasConfig && (
                <div className="plg-form">
                  {primary.map((field) => renderField(plugin, field))}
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
                      {showAdvanced[plugin.id] && advanced.map((field) => renderField(plugin, field))}
                    </>
                  )}
                  <div className="plg-foot">
                    <button
                      type="button"
                      className="btn quiet"
                      disabled={!serverSupported || busyId === `test:${plugin.id}`}
                      onClick={() => void testConnection(plugin)}
                    >
                      {busyId === `test:${plugin.id}` ? "Testing…" : "Test connection"}
                    </button>
                    {!confirming && (
                      <button type="button" className="btn quiet" disabled={!serverSupported} onClick={() => setConfirmRemove(plugin.id)}>
                        Remove
                      </button>
                    )}
                  </div>
                </div>
              )}

              {!isOpen && !confirming && (
                <div className="plg-foot">
                  <button type="button" className="btn quiet" disabled={!serverSupported} onClick={() => setConfirmRemove(plugin.id)}>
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
                      disabled={!serverSupported || busyId === `rm:${plugin.id}`}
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
              disabled={!serverSupported || busyId === `add:${entry.id}`}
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
  disabled,
  draft,
  onDraft,
  onSaveDraft,
  secretDraft,
  onSecretDraft,
  onSaveSecret,
  onConnectAccount,
  onChange,
  busy,
}: {
  plugin: PluginDescriptor;
  field: PluginConfigField;
  catalog: ModelEntry[];
  bridge: Bridge;
  disabled: boolean;
  draft: string | undefined;
  onDraft: (v: string) => void;
  onSaveDraft: (v: string) => void;
  secretDraft: string;
  onSecretDraft: (v: string) => void;
  onSaveSecret: () => void;
  onConnectAccount: () => void;
  onChange: (v: string | boolean) => void;
  busy: boolean;
}) {
  const stored = plugin.values?.[field.key] ?? field.default ?? "";
  const textValue = draft !== undefined ? draft : String(stored);
  const isStoredSecret = field.type === "secret" && (plugin.configuredSecrets ?? []).includes(field.key);
  const saveIfChanged = () => {
    if (draft !== undefined && draft !== String(stored)) onSaveDraft(draft);
  };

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
              disabled={disabled}
              placeholder={isStoredSecret ? "Stored securely — paste to replace" : field.placeholder ?? "Paste secret"}
              value={secretDraft}
              onChange={(e) => onSecretDraft(e.target.value)}
            />
            <button type="button" className="btn quiet" disabled={disabled || !secretDraft.trim() || busy} onClick={onSaveSecret}>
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
            aria-checked={Boolean(stored)}
            aria-label={field.label}
            disabled={disabled}
            onClick={() => onChange(!stored)}
          />
        )}
        {field.type === "text" && (
          <input
            id={`plg-${plugin.id}-${field.key}`}
            className="sinput"
            type="text"
            spellCheck={false}
            disabled={disabled}
            placeholder={field.placeholder}
            value={textValue}
            onChange={(e) => onDraft(e.target.value)}
            onBlur={saveIfChanged}
            onKeyDown={(e) => e.key === "Enter" && saveIfChanged()}
          />
        )}
        {field.type === "schedule" && (
          <input
            id={`plg-${plugin.id}-${field.key}`}
            className="sinput mono"
            type="text"
            spellCheck={false}
            disabled={disabled}
            placeholder={field.placeholder ?? "Weekdays 09:00"}
            value={textValue}
            onChange={(e) => onDraft(e.target.value)}
            onBlur={saveIfChanged}
            onKeyDown={(e) => e.key === "Enter" && saveIfChanged()}
          />
        )}
        {field.type === "folder" && (
          <div className="plg-inline">
            <input
              id={`plg-${plugin.id}-${field.key}`}
              className="sinput mono"
              type="text"
              spellCheck={false}
              disabled={disabled}
              placeholder={field.placeholder ?? "/path/to/folder"}
              value={textValue}
              onChange={(e) => onDraft(e.target.value)}
              onBlur={saveIfChanged}
              onKeyDown={(e) => e.key === "Enter" && saveIfChanged()}
            />
            <button
              type="button"
              className="btn quiet"
              disabled={disabled}
              onClick={() => void bridge.pickFolder(textValue || null).then((p) => p && onChange(p), () => {})}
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
            disabled={disabled || busy}
            onClick={onConnectAccount}
          >
            {busy ? "Connecting…" : String(stored) ? `Connected (${String(stored)})` : "Connect account"}
          </button>
        )}
        {field.type === "select" && (
          <select
            id={`plg-${plugin.id}-${field.key}`}
            className="sinput"
            disabled={disabled}
            value={String(stored)}
            onChange={(e) => onChange(e.target.value)}
          >
            {!String(stored) && <option value="">Select…</option>}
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
            disabled={disabled}
            value={String(stored)}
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
