// Settings: General, Appearance, Providers, Server and pairing, Updates and
// safe mode, then the group of the product. A row has one title, one
// sentence, and one control. A `rule` line divides rows. There is no `More`
// or `Advanced` page.

import * as Clipboard from "expo-clipboard";
import Constants from "expo-constants";
import { useMemo, useRef, useState, type ReactNode } from "react";
import { Alert, View } from "react-native";
import pkg from "../../package.json";
import { serverShortcutUrl } from "../lib/deepLinks";
import { providerStates } from "../lib/models";
import type { UpdateCheck } from "../lib/ota";
import { useOta } from "../lib/otaRuntime";
import { formatRoute, routeKind } from "../lib/pairing";
import { serverDisplayName, serverKeyOf, useAppState, useStore, type Appearance } from "../lib/store";
import { useTheme } from "../theme/ThemeProvider";
import { radius } from "../theme/tokens";
import { BrandMark } from "./BrandMark";
import { chatEnabledOf, createShellContext, pluginsOf, useProducts, workspaceOf } from "./contributions";
import { ErrorGuard } from "./FailedPartCard";
import { MobilePluginSettings } from "./PluginSettings";
import { ProviderIcon } from "./ProviderIcon";
import { Button, Rule, SectionLabel, Segmented, Sheet, T } from "./ui";

export function Group({ title, children }: { title: string; children: ReactNode }) {
  const { c } = useTheme();
  return (
    <View>
      <SectionLabel>{title}</SectionLabel>
      <View style={{ marginHorizontal: 16, borderRadius: radius.card, backgroundColor: c.block, overflow: "hidden" }}>{children}</View>
    </View>
  );
}

export function SettingRow({ title, sentence, control, first }: { title: string; sentence?: string; control?: ReactNode; first?: boolean }) {
  return (
    <View>
      {first ? null : <Rule />}
      <View style={{ minHeight: 48, flexDirection: "row", alignItems: "center", paddingHorizontal: 12, paddingVertical: 10, gap: 12 }}>
        <View style={{ flex: 1 }}>
          <T variant="ui">{title}</T>
          {sentence ? (
            <T variant="meta" tone="ink3" style={{ marginTop: 2 }}>
              {sentence}
            </T>
          ) : null}
        </View>
        {control}
      </View>
    </View>
  );
}

function checkText(check: UpdateCheck): string {
  switch (check.state) {
    case "current":
      return "This is the newest version.";
    case "available":
      return `Version ${check.manifest.version} is ready.`;
    case "incompatible":
      return `Version ${check.manifest.version} needs a new build of the app.`;
    case "error":
      return check.reason;
  }
}

export function SettingsSheet({
  visible,
  onClose,
  onRequestAddServer,
  onRequestLauncher,
}: {
  visible: boolean;
  onClose: () => void;
  onRequestAddServer?: () => void;
  onRequestLauncher?: () => void;
}) {
  const store = useStore();
  const state = useAppState();
  const products = useProducts();
  const ota = useOta();
  const [check, setCheck] = useState<UpdateCheck | null>(null);
  const [checking, setChecking] = useState(false);
  const afterDismiss = useRef<null | "add" | "launcher">(null);
  const ctx = createShellContext(store, state, null, {
    openScreen: (id, params) => {
      onClose();
      store.getShellNav()?.openScreen(id, params);
    },
    openChat: (opts) => {
      onClose();
      store.getShellNav()?.openChat(opts);
    },
    goBack: () => store.getShellNav()?.goBack?.(),
    canGoBack: () => store.getShellNav()?.canGoBack?.() ?? false,
    currentRoute: () => store.getShellNav()?.currentRoute?.() ?? null,
  });
  const server = state.server;
  const providers = providerStates(state.snapshot.providers);
  const version = ota?.controller.currentVersion ?? Constants.expoConfig?.version ?? pkg.version;
  const ProductSettings = products.find((p) => p.Settings)?.Settings;
  const declaredPlugins = useMemo(() => pluginsOf(products), [products]);
  const isThreads = workspaceOf(products) === "threads";
  const canDraftChat = isThreads || chatEnabledOf(products);
  const threads = visible ? store.threads() : [];
  const activeCount = visible ? threads.filter((t) => t.status === "running" || t.status === "waiting").length : 0;

  return (
    <Sheet
      visible={visible}
      onClose={onClose}
      onDismiss={() => {
        const next = afterDismiss.current;
        if (!next) return;
        afterDismiss.current = null;
        if (next === "add") {
          if (onRequestAddServer) onRequestAddServer();
          else store.setAddServerOpen(true);
        } else if (next === "launcher") {
          if (onRequestLauncher) onRequestLauncher();
          else store.setLauncherOpen(true);
        }
      }}
      ground="stage"
      title={
        <View style={{ flexDirection: "row", alignItems: "center", gap: 8 }} accessibilityRole="header">
          <BrandMark size={16} tone="brand" />
          <T variant="title">Helyx</T>
          <T variant="title" style={{ fontFamily: "HankenGrotesk_400Regular" }}>
            {products[0]?.word ?? ""}
          </T>
          <T variant="meta" tone="ink3">
            {version}
          </T>
        </View>
      }
    >
      <Group title="General">
        <SettingRow first title="Text size" sentence="It follows the text size of the system." />
      </Group>

      <Group title="Appearance">
        <View style={{ padding: 10 }}>
          <Segmented<Appearance>
            value={state.appearance}
            onChange={(a) => store.setAppearance(a)}
            options={[
              { value: "system", label: "System" },
              { value: "light", label: "Light" },
              { value: "dark", label: "Dark" },
            ]}
          />
        </View>
      </Group>

      {providers.length ? (
        <Group title="Providers">
          {providers.map((p, i) => (
            <View key={p.id}>
              {i > 0 ? <Rule /> : null}
              <View style={{ minHeight: 48, flexDirection: "row", alignItems: "center", gap: 8, paddingHorizontal: 12, paddingVertical: 10 }}>
                <ProviderIcon id={p.id} />
                <View style={{ flex: 1 }}>
                  <T variant="ui">{p.name}</T>
                  <T variant="meta" tone="ink3">
                    {p.state}
                  </T>
                </View>
              </View>
            </View>
          ))}
          <Rule />
          <View style={{ paddingHorizontal: 12, paddingVertical: 8 }}>
            <T variant="meta" tone="ink3">
              CLI providers manage their own sign-in and billing, which may charge a plan or an API key.
            </T>
          </View>
        </Group>
      ) : null}

      <Group title="Server and pairing">
        <SettingRow
          first
          title={server ? serverDisplayName(server) : "No server"}
          sentence={server?.kind === "paired" ? `Paired ${new Date(server.pairedAt * 1000).toLocaleDateString()}` : server ? "Local server" : undefined}
        />
        {server?.routes.map((r, i) => (
          <View key={formatRoute(r)}>
            <Rule />
            <View style={{ minHeight: 44, flexDirection: "row", alignItems: "center", paddingHorizontal: 12 }}>
              <T variant="mono" tone={i === 0 ? "ink" : "ink2"} style={{ flex: 1, fontWeight: i === 0 ? "500" : "400" }}>
                {formatRoute(r)}
              </T>
              <T variant="meta" tone="ink3">
                {`${routeKind(r.host)}${i === 0 ? " · In use" : " · Standby"}`}
              </T>
            </View>
          </View>
        ))}
        {server ? (
          <SettingRow
            title="Shortcut link"
            sentence={serverShortcutUrl(server, state.servers)}
            control={
              <Button
                label="Copy"
                kind="quiet"
                height={34}
                onPress={() => {
                  const link = serverShortcutUrl(server, state.servers);
                  void Clipboard.setStringAsync(link).then(() => store.showToast("Copied Shortcut link"));
                }}
              />
            }
          />
        ) : null}
        <Rule />
        <View style={{ flexDirection: "row", gap: 8, padding: 10 }}>
          {!ota?.boot.safeMode && state.servers.length >= 2 ? (
            <Button
              label="All apps"
              kind="quiet"
              style={{ flex: 1 }}
              onPress={() => {
                afterDismiss.current = "launcher";
                onClose();
              }}
            />
          ) : null}
          <Button
            label="Pair another"
            kind="quiet"
            style={{ flex: 1 }}
            onPress={() => {
              afterDismiss.current = "add";
              onClose();
            }}
          />
          {server ? (
            <Button
              label="Forget"
              kind="quiet"
              style={{ flex: 1 }}
              onPress={() => {
                Alert.alert("Forget server?", `Remove "${serverDisplayName(server)}" from this device?`, [
                  { text: "Cancel", style: "cancel" },
                  {
                    text: "Forget",
                    style: "destructive",
                    onPress: () => {
                      onClose();
                      void store.forget();
                    },
                  },
                ]);
              }}
            />
          ) : null}
        </View>
      </Group>

      <Group title="Notifications">
        <SettingRow
          first
          title="Activity alerts"
          sentence="Alerts arrive when an agent asks a question or waits for input."
        />
      </Group>

      <Group title="Usage">
        <SettingRow
          first
          title="Recent activity"
          sentence={`${threads.length} ${threads.length === 1 ? "session" : "sessions"} on this server${activeCount > 0 ? ` · ${activeCount} active` : ""}.`}
        />
      </Group>

      <Group title="Schedules">
        <SettingRow
          first
          title="Scheduled tasks"
          sentence="Recurring runs execute on your server automatically."
          control={
            canDraftChat ? (
              <Button
                label="Draft"
                kind="quiet"
                height={34}
                onPress={() => {
                  onClose();
                  store.draftNewThread("Schedule a recurring task: ");
                }}
              />
            ) : undefined
          }
        />
      </Group>

      <MobilePluginSettings
        key={server ? serverKeyOf(server) : "none"}
        store={store}
        initialPlugins={declaredPlugins}
      />

      <Group title="Recovery and updates">
        <SettingRow first title="Version" sentence={version} />
        <SettingRow
          title="Safe mode"
          sentence={ota?.boot.safeMode ? "On: Helyx is resting. Your data is safe." : "Off. Two failed starts in a row turn it on."}
          control={ota?.boot.safeMode ? <Button label="Resume" kind="quiet" onPress={() => void ota.controller.leaveSafeMode()} /> : null}
        />
        <SettingRow
          title="Check for an update"
          sentence={
            !ota?.controller.enabled
              ? "Over-the-wire updates are disabled in this build."
              : check
                ? checkText(check)
                : "The server of your pairing ships the bundles."
          }
          control={
            !ota?.controller.enabled ? null : check?.state === "available" ? (
              <Button
                label="Update"
                kind="ink"
                disabled={checking}
                onPress={async () => {
                  if (!ota) return;
                  setChecking(true);
                  try {
                    if (!(await ota.controller.applyUpdate())) setCheck({ state: "error", reason: "No matching verified update is available." });
                  } catch (error) {
                    setCheck({ state: "error", reason: error instanceof Error ? error.message : "The update could not be downloaded." });
                  } finally {
                    setChecking(false);
                  }
                }}
              />
            ) : (
              <Button
                label={checking ? "Checking…" : "Check"}
                kind="quiet"
                disabled={!ota || checking}
                onPress={async () => {
                  if (!ota) return;
                  setChecking(true);
                  setCheck(await ota.controller.checkForUpdate());
                  setChecking(false);
                }}
              />
            )
          }
        />
      </Group>

      {ProductSettings ? (
        <ErrorGuard name="Product settings">
          <ProductSettings ctx={ctx} />
        </ErrorGuard>
      ) : null}
    </Sheet>
  );
}
