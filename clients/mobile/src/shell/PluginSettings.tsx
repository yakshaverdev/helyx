// Declarative Plugin Settings for Mobile: installed plugins (toggle, typed
// `config_schema` form across all 8 field types, masked write-only secrets,
// inline test proof, blast-radius warning on remove) plus registry/tap search
// and install (#1175).

import { useCallback, useEffect, useRef, useState } from "react";
import { Alert, Switch, TextInput, View } from "react-native";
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
import type { Store } from "../lib/store";
import type { Snapshot } from "../lib/types";
import { useTheme } from "../theme/ThemeProvider";
import { radius } from "../theme/tokens";
import { Button, Rule, SectionLabel, T } from "./ui";

const UNAVAILABLE_MSG = "Plugin management is not available on this server.";

type PluginOpResult = { ok: true; data: Record<string, unknown> } | { ok: false; error: string; unsupported: boolean };

function isUnknownPluginOp(msg: string): boolean {
  return /unknown_op|unknown operation|not_implemented|not implemented|unsupported/i.test(msg);
}

/** Sends a plugin op via `store.silentSend` and resolves when the wire reply or failure arrives. */
function usePluginInvoker(store: Store, onConnectionReset: () => void) {
  const pendingRef = useRef(new Map<number, (result: PluginOpResult) => void>());
  const earlyRef = useRef(new Map<number, PluginOpResult>());
  const inFlightRef = useRef(0);
  const resetCbRef = useRef(onConnectionReset);
  resetCbRef.current = onConnectionReset;

  useEffect(() => {
    const deliver = (send: number, result: PluginOpResult) => {
      const resolve = pendingRef.current.get(send);
      if (resolve) {
        pendingRef.current.delete(send);
        resolve(result);
      } else if (inFlightRef.current > 0) {
        earlyRef.current.set(send, result);
      }
    };
    const offReplies = store.onReplies((snapshot: Snapshot) => {
      if (pendingRef.current.size === 0 && inFlightRef.current === 0) return;
      for (const reply of snapshot.replies) {
        if (reply.type !== "custom") continue;
        try {
          const parsed = JSON.parse(reply.json) as unknown;
          deliver(reply.send, { ok: true, data: parsed && typeof parsed === "object" ? (parsed as Record<string, unknown>) : {} });
        } catch {
          deliver(reply.send, { ok: true, data: {} });
        }
      }
      for (const entry of snapshot.outcomes) {
        if (entry.outcome.type === "pending") continue;
        if (entry.outcome.type === "ok") {
          deliver(entry.send, { ok: true, data: {} });
        } else {
          const msg = entry.outcome.reason || "Request failed";
          deliver(entry.send, { ok: false, error: msg, unsupported: isUnknownPluginOp(msg) });
        }
      }
    });
    const offReset = store.onReset((scope) => {
      if (scope !== "connection") return;
      for (const resolve of pendingRef.current.values()) {
        resolve({ ok: false, error: "Connection reset", unsupported: false });
      }
      pendingRef.current.clear();
      earlyRef.current.clear();
      resetCbRef.current();
    });
    return () => {
      offReplies();
      offReset();
      pendingRef.current.clear();
      earlyRef.current.clear();
    };
  }, [store]);

  return useCallback(
    async (op: string, params: Record<string, unknown>): Promise<PluginOpResult> => {
      inFlightRef.current += 1;
      try {
        let sendId: number | null = null;
        let settled = false;
        return await new Promise<PluginOpResult>((resolve) => {
          const done = (res: PluginOpResult) => {
            if (settled) return;
            settled = true;
            if (sendId !== null) pendingRef.current.delete(sendId);
            resolve(res);
          };
          void store
            .silentSend(() => store.bridge.invokeOp(op, JSON.stringify(params)))
            .then(
              (id) => {
                sendId = id;
                inFlightRef.current = Math.max(0, inFlightRef.current - 1);
                const early = earlyRef.current.get(id);
                if (early) {
                  earlyRef.current.delete(id);
                  done(early);
                } else if (!settled) {
                  pendingRef.current.set(id, done);
                }
              },
              (err) => {
                inFlightRef.current = Math.max(0, inFlightRef.current - 1);
                const msg = err instanceof Error ? err.message : String(err);
                done({ ok: false, error: msg, unsupported: isUnknownPluginOp(msg) });
              },
            );
        });
      } catch (err) {
        inFlightRef.current = Math.max(0, inFlightRef.current - 1);
        const msg = err instanceof Error ? err.message : String(err);
        return { ok: false, error: msg, unsupported: isUnknownPluginOp(msg) };
      }
    },
    [store],
  );
}

export interface MobilePluginSettingsProps {
  store: Store;
  initialPlugins?: PluginDescriptor[];
  initialRegistry?: RegistryPlugin[];
}

export function MobilePluginSettings({
  store,
  initialPlugins,
  initialRegistry,
}: MobilePluginSettingsProps) {
  const { c } = useTheme();
  const initialPluginsRef = useRef<PluginDescriptor[]>(initialPlugins ?? []);
  initialPluginsRef.current = initialPlugins ?? [];
  const removedIdsRef = useRef(new Set<string>());
  const writeSeqRef = useRef(new Map<string, number>());
  const connGenRef = useRef(0);

  const [connEpoch, setConnEpoch] = useState(0);
  const [plugins, setPlugins] = useState<PluginDescriptor[]>(() => initialPlugins ?? []);
  const [registry, setRegistry] = useState<RegistryPlugin[]>(() => initialRegistry ?? []);
  const [serverSupported, setServerSupported] = useState(true);
  const [query, setQuery] = useState("");
  const [expanded, setExpanded] = useState<Record<string, boolean>>({});
  const [showAdvanced, setShowAdvanced] = useState<Record<string, boolean>>({});
  const [fieldDrafts, setFieldDrafts] = useState<Record<string, string>>({});
  const [secretDrafts, setSecretDrafts] = useState<Record<string, string>>({});

  // Clear all per-server drafts & state whenever the connection changes so a
  // secret typed for server A can never be sent to server B.
  const handleConnectionReset = useCallback(() => {
    connGenRef.current += 1;
    removedIdsRef.current.clear();
    writeSeqRef.current.clear();
    setSecretDrafts({});
    setFieldDrafts({});
    setExpanded({});
    setShowAdvanced({});
    setServerSupported(true);
    setPlugins(initialPluginsRef.current);
    setConnEpoch((n) => n + 1);
  }, []);

  const invoke = usePluginInvoker(store, handleConnectionReset);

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

  // Fetch `plugins.list` once per connection (never on unstable array props).
  useEffect(() => {
    let live = true;
    const gen = connGenRef.current;
    void invoke("plugins.list", {}).then((res) => {
      if (!live || gen !== connGenRef.current) return;
      if (!res.ok) {
        if (res.unsupported) setServerSupported(false);
        return;
      }
      setServerSupported(true);
      const remote = parsePluginDescriptors(res.data.plugins);
      if (remote.length > 0) {
        const byId = new Map(initialPluginsRef.current.filter((p) => !removedIdsRef.current.has(p.id)).map((p) => [p.id, p]));
        for (const p of remote) byId.set(p.id, p);
        setPlugins([...byId.values()]);
      }
      if (Array.isArray(res.data.registry)) {
        const parsed = (res.data.registry as unknown[])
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
    });
    return () => {
      live = false;
    };
  }, [invoke, connEpoch]);

  const updatePlugin = (id: string, fn: (p: PluginDescriptor) => PluginDescriptor) => {
    setPlugins((list) => list.map((p) => (p.id === id ? fn(p) : p)));
  };

  const nextWriteSeq = (id: string): number => {
    const seq = (writeSeqRef.current.get(id) ?? 0) + 1;
    writeSeqRef.current.set(id, seq);
    return seq;
  };

  const toggleEnabled = (plugin: PluginDescriptor) => {
    const enabled = !plugin.enabled;
    const gen = connGenRef.current;
    const seq = nextWriteSeq(plugin.id);
    updatePlugin(plugin.id, (p) => ({ ...p, enabled }));
    void invoke("plugins.configure", { id: plugin.id, enabled }).then((res) => {
      if (gen !== connGenRef.current) return;
      if (!res.ok) {
        if (writeSeqRef.current.get(plugin.id) === seq) {
          updatePlugin(plugin.id, (p) => ({ ...p, enabled: !enabled }));
        }
        if (res.unsupported) {
          setServerSupported(false);
          store.showToast(UNAVAILABLE_MSG);
        } else {
          store.showToast(res.error);
        }
      }
    });
  };

  const saveFieldValue = (plugin: PluginDescriptor, field: PluginConfigField, value: string | boolean) => {
    if (field.type === "secret") return;
    const previous = plugin.values;
    const next = stripSecrets(plugin.configSchema, { ...(previous ?? {}), [field.key]: value });
    const gen = connGenRef.current;
    const seq = nextWriteSeq(plugin.id);
    updatePlugin(plugin.id, (p) => ({ ...p, values: next }));
    void invoke("plugins.configure", { id: plugin.id, values: next }).then((res) => {
      if (gen !== connGenRef.current) return;
      if (!res.ok) {
        if (writeSeqRef.current.get(plugin.id) === seq) {
          updatePlugin(plugin.id, (p) => ({ ...p, values: previous }));
        }
        if (res.unsupported) {
          setServerSupported(false);
          store.showToast(UNAVAILABLE_MSG);
        } else {
          store.showToast(res.error);
        }
      }
    });
  };

  const connectAccount = (plugin: PluginDescriptor, field: PluginConfigField) => {
    const gen = connGenRef.current;
    void invoke("plugins.connect_account", { id: plugin.id, key: field.key }).then((res) => {
      if (gen !== connGenRef.current) return;
      if (!res.ok) {
        if (res.unsupported) {
          setServerSupported(false);
          store.showToast("Account sign-in is not available on this server.");
        } else {
          store.showToast(res.error);
        }
        return;
      }
      const account = typeof res.data.account === "string" && res.data.account.trim() ? res.data.account.trim() : null;
      if (!account) {
        store.showToast("Account sign-in did not return an account identity.");
        return;
      }
      const next = stripSecrets(plugin.configSchema, { ...(plugin.values ?? {}), [field.key]: account });
      updatePlugin(plugin.id, (p) => ({ ...p, values: next }));
      store.showToast(`Connected ${account}`);
    });
  };

  const saveSecret = (plugin: PluginDescriptor, field: PluginConfigField) => {
    const key = `${plugin.id}:${field.key}`;
    const value = (secretDrafts[key] ?? "").trim();
    if (!value) return;
    const gen = connGenRef.current;
    void invoke("plugins.set_secret", { id: plugin.id, key: field.key, value }).then((res) => {
      if (gen !== connGenRef.current) return;
      if (res.ok) {
        setSecretDrafts((d) => ({ ...d, [key]: "" }));
        updatePlugin(plugin.id, (p) => ({
          ...p,
          configuredSecrets: [...new Set([...(p.configuredSecrets ?? []), field.key])],
        }));
        store.showToast(`${field.label} saved securely`);
      } else if (res.unsupported) {
        setServerSupported(false);
        store.showToast(UNAVAILABLE_MSG);
      } else {
        store.showToast(res.error || `Could not save ${field.label}`);
      }
    });
  };

  const testPlugin = (plugin: PluginDescriptor) => {
    const gen = connGenRef.current;
    void invoke("plugins.test", { id: plugin.id }).then((res) => {
      if (gen !== connGenRef.current) return;
      if (res.ok) {
        const proof = typeof res.data.proof === "string" ? res.data.proof : "Connected";
        updatePlugin(plugin.id, (p) => ({ ...p, status: { ok: res.data.ok !== false, proof } }));
      } else {
        if (res.unsupported) setServerSupported(false);
        updatePlugin(plugin.id, (p) => ({ ...p, status: { ok: false, proof: res.unsupported ? UNAVAILABLE_MSG : res.error } }));
      }
    });
  };

  const confirmRemove = (plugin: PluginDescriptor) => {
    Alert.alert(`Remove ${plugin.name}?`, removalWarning(plugin), [
      { text: "Cancel", style: "cancel" },
      {
        text: "Remove",
        style: "destructive",
        onPress: () => {
          const gen = connGenRef.current;
          void invoke("plugins.remove", { id: plugin.id }).then((res) => {
            if (gen !== connGenRef.current) return;
            if (res.ok) {
              removedIdsRef.current.add(plugin.id);
              setPlugins((list) => list.filter((p) => p.id !== plugin.id));
              store.showToast(`Removed ${plugin.name}`);
            } else if (res.unsupported) {
              setServerSupported(false);
              store.showToast(UNAVAILABLE_MSG);
            } else {
              store.showToast(res.error);
            }
          });
        },
      },
    ]);
  };

  const installPlugin = (entry: RegistryPlugin) => {
    const gen = connGenRef.current;
    void invoke("plugins.install", { id: entry.id, source: entry.source }).then((res) => {
      if (gen !== connGenRef.current) return;
      if (res.ok) {
        removedIdsRef.current.delete(entry.id);
        setPlugins((list) =>
          list.some((p) => p.id === entry.id)
            ? list
            : [...list, { id: entry.id, name: entry.name, description: entry.description, source: entry.source, enabled: true, access: entry.access }],
        );
        setRegistry((list) => list.map((r) => (r.id === entry.id ? { ...r, installed: true } : r)));
        store.showToast(`Installed ${entry.name}`);
      } else if (res.unsupported) {
        setServerSupported(false);
        store.showToast(UNAVAILABLE_MSG);
      } else {
        store.showToast(res.error);
      }
    });
  };

  const installedIds = new Set(plugins.map((p) => p.id));
  const matches = filterRegistryPlugins(
    registry.filter((r) => !installedIds.has(r.id) && !r.installed),
    query,
  );

  return (
    <View>
      <SectionLabel>Plugins</SectionLabel>
      <View style={{ marginHorizontal: 16, borderRadius: radius.card, backgroundColor: c.block, overflow: "hidden" }}>
        {!serverSupported ? (
          <View style={{ paddingHorizontal: 12, paddingTop: 10 }}>
            <T variant="meta" tone="ink3">
              {UNAVAILABLE_MSG}
            </T>
          </View>
        ) : null}
        {plugins.length === 0 ? (
          <View style={{ padding: 12 }}>
            <T variant="meta" tone="ink3">
              No optional plugins installed yet.
            </T>
          </View>
        ) : (
          plugins.map((plugin, idx) => {
            const open = !!expanded[plugin.id];
            const { primary, advanced } = partitionConfigFields(plugin.configSchema);
            const hasConfig = primary.length > 0 || advanced.length > 0;
            const missing = missingRequiredFields(plugin);
            return (
              <View key={plugin.id}>
                {idx > 0 ? <Rule /> : null}
                <View style={{ paddingHorizontal: 12, paddingVertical: 10, gap: 6 }}>
                  <View style={{ flexDirection: "row", alignItems: "center", gap: 10 }}>
                    <View style={{ flex: 1 }}>
                      <T variant="ui">{plugin.name}</T>
                      <T variant="meta" tone="ink3">
                        {plugin.source ? `${plugin.source} · ${plugin.description}` : plugin.description}
                      </T>
                      {plugin.status ? (
                        <T variant="meta" tone={plugin.status.ok ? "ink" : "youInk"} style={{ marginTop: 2 }}>
                          {plugin.status.proof}
                        </T>
                      ) : null}
                      {missing.length > 0 && plugin.enabled ? (
                        <T variant="meta" tone="ink3">
                          Needs setup: {missing.join(", ")}
                        </T>
                      ) : null}
                    </View>
                    <Switch
                      value={plugin.enabled}
                      disabled={!serverSupported}
                      onValueChange={() => toggleEnabled(plugin)}
                      accessibilityLabel={`Enable ${plugin.name}`}
                    />
                  </View>

                  <View style={{ flexDirection: "row", gap: 8 }}>
                    {hasConfig ? (
                      <Button label={open ? "Hide" : "Configure"} kind="quiet" height={34} onPress={() => setExpanded((e) => ({ ...e, [plugin.id]: !open }))} />
                    ) : null}
                    <Button label="Remove" kind="quiet" height={34} disabled={!serverSupported} onPress={() => confirmRemove(plugin)} />
                  </View>

                  {open && hasConfig ? (
                    <View style={{ gap: 10, paddingTop: 6 }}>
                      {primary.map((field) => (
                        <MobileFieldRow
                          key={field.key}
                          plugin={plugin}
                          field={field}
                          disabled={!serverSupported}
                          draft={fieldDrafts[`${plugin.id}:${field.key}`]}
                          onDraft={(v) => setFieldDrafts((d) => ({ ...d, [`${plugin.id}:${field.key}`]: v }))}
                          onSaveDraft={(v) => {
                            setFieldDrafts((d) => {
                              const next = { ...d };
                              delete next[`${plugin.id}:${field.key}`];
                              return next;
                            });
                            saveFieldValue(plugin, field, v);
                          }}
                          secretDraft={secretDrafts[`${plugin.id}:${field.key}`] ?? ""}
                          onSecretDraft={(v) => setSecretDrafts((d) => ({ ...d, [`${plugin.id}:${field.key}`]: v }))}
                          onSaveSecret={() => saveSecret(plugin, field)}
                          onConnectAccount={() => connectAccount(plugin, field)}
                          onChange={(v) => saveFieldValue(plugin, field, v)}
                        />
                      ))}
                      {advanced.length > 0 ? (
                        <View style={{ gap: 8 }}>
                          <Button
                            label={showAdvanced[plugin.id] ? "Fewer options" : "More options"}
                            kind="ghost"
                            height={32}
                            onPress={() => setShowAdvanced((s) => ({ ...s, [plugin.id]: !s[plugin.id] }))}
                          />
                          {showAdvanced[plugin.id]
                            ? advanced.map((field) => (
                                <MobileFieldRow
                                  key={field.key}
                                  plugin={plugin}
                                  field={field}
                                  disabled={!serverSupported}
                                  draft={fieldDrafts[`${plugin.id}:${field.key}`]}
                                  onDraft={(v) => setFieldDrafts((d) => ({ ...d, [`${plugin.id}:${field.key}`]: v }))}
                                  onSaveDraft={(v) => {
                                    setFieldDrafts((d) => {
                                      const next = { ...d };
                                      delete next[`${plugin.id}:${field.key}`];
                                      return next;
                                    });
                                    saveFieldValue(plugin, field, v);
                                  }}
                                  secretDraft={secretDrafts[`${plugin.id}:${field.key}`] ?? ""}
                                  onSecretDraft={(v) => setSecretDrafts((d) => ({ ...d, [`${plugin.id}:${field.key}`]: v }))}
                                  onSaveSecret={() => saveSecret(plugin, field)}
                                  onConnectAccount={() => connectAccount(plugin, field)}
                                  onChange={(v) => saveFieldValue(plugin, field, v)}
                                />
                              ))
                            : null}
                        </View>
                      ) : null}
                      <Button label="Test connection" kind="quiet" height={36} disabled={!serverSupported} onPress={() => testPlugin(plugin)} />
                    </View>
                  ) : null}
                </View>
              </View>
            );
          })
        )}

        <Rule />
        <View style={{ padding: 12, gap: 8 }}>
          <TextInput
            value={query}
            onChangeText={setQuery}
            placeholder="Search registry & taps…"
            placeholderTextColor={c.ink3}
            accessibilityLabel="Search plugins"
            style={{
              minHeight: 40,
              borderRadius: radius.button,
              borderWidth: 1,
              borderColor: c.line,
              paddingHorizontal: 10,
              color: c.ink,
            }}
          />
          {matches.map((entry) => (
            <View key={entry.id} style={{ flexDirection: "row", alignItems: "center", gap: 10, paddingVertical: 4 }}>
              <View style={{ flex: 1 }}>
                <T variant="ui">{entry.name}</T>
                <T variant="meta" tone="ink3">
                  {`${entry.job} · ${entry.source} · ${entry.description}`}
                </T>
              </View>
              <Button label="Install" kind="quiet" height={34} disabled={!serverSupported} onPress={() => installPlugin(entry)} />
            </View>
          ))}
        </View>
      </View>
    </View>
  );
}

function MobileFieldRow({
  plugin,
  field,
  disabled,
  draft,
  onDraft,
  onSaveDraft,
  secretDraft,
  onSecretDraft,
  onSaveSecret,
  onConnectAccount,
  onChange,
}: {
  plugin: PluginDescriptor;
  field: PluginConfigField;
  disabled: boolean;
  draft: string | undefined;
  onDraft: (v: string) => void;
  onSaveDraft: (v: string) => void;
  secretDraft: string;
  onSecretDraft: (v: string) => void;
  onSaveSecret: () => void;
  onConnectAccount: () => void;
  onChange: (v: string | boolean) => void;
}) {
  const { c } = useTheme();
  const stored = plugin.values?.[field.key] ?? field.default ?? "";
  const textValue = draft !== undefined ? draft : String(stored);
  const storedSecret = field.type === "secret" && (plugin.configuredSecrets ?? []).includes(field.key);
  const saveIfChanged = () => {
    if (draft !== undefined && draft !== String(stored)) onSaveDraft(draft);
  };
  const inputStyle = {
    minHeight: 38,
    borderRadius: radius.button,
    borderWidth: 1,
    borderColor: c.line,
    paddingHorizontal: 10,
    color: c.ink,
    flex: 1,
  };

  return (
    <View style={{ gap: 4 }}>
      <T variant="label">
        {field.label}
        {field.required ? " *" : ""}
      </T>
      {field.help ? (
        <T variant="meta" tone="ink3">
          {field.help}
        </T>
      ) : null}
      {field.type === "secret" ? (
        <View style={{ flexDirection: "row", gap: 8, alignItems: "center" }}>
          <TextInput
            value={secretDraft}
            onChangeText={onSecretDraft}
            editable={!disabled}
            secureTextEntry
            autoComplete="off"
            autoCorrect={false}
            placeholder={storedSecret ? "Stored securely" : field.placeholder ?? "Paste secret"}
            placeholderTextColor={c.ink3}
            accessibilityLabel={field.label}
            style={inputStyle}
          />
          <Button label="Save" kind="quiet" height={38} disabled={disabled || !secretDraft.trim()} onPress={onSaveSecret} />
        </View>
      ) : field.type === "toggle" ? (
        <Switch value={Boolean(stored)} disabled={disabled} onValueChange={(v) => onChange(v)} accessibilityLabel={field.label} />
      ) : field.type === "account" ? (
        <Button
          label={String(stored) ? `Connected (${String(stored)})` : "Connect account"}
          kind="quiet"
          height={36}
          disabled={disabled}
          onPress={onConnectAccount}
        />
      ) : field.type === "select" && field.options?.length ? (
        <View style={{ flexDirection: "row", flexWrap: "wrap", gap: 6 }}>
          {field.options.map((o) => (
            <Button
              key={o.value}
              label={o.label}
              kind={String(stored) === o.value ? "ink" : "quiet"}
              height={34}
              disabled={disabled}
              onPress={() => onChange(o.value)}
            />
          ))}
        </View>
      ) : (
        <TextInput
          value={textValue}
          onChangeText={onDraft}
          onEndEditing={saveIfChanged}
          onSubmitEditing={saveIfChanged}
          editable={!disabled}
          placeholder={field.placeholder ?? (field.type === "schedule" ? "Weekdays 09:00" : field.type === "folder" ? "/path/to/folder" : field.type === "model" ? "provider/model" : "")}
          placeholderTextColor={c.ink3}
          autoCorrect={false}
          accessibilityLabel={field.label}
          style={inputStyle}
        />
      )}
    </View>
  );
}
