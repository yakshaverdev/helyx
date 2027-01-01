// Home launcher grid shown on cold start when 2+ servers are paired.
// Keeps the last active server connected so tapping it opens instantly, lets
// users switch to any paired app in one tap, copy iOS Shortcut links
// (`helyx://server/<name>`), or pair another app.

import * as Clipboard from "expo-clipboard";
import { useState } from "react";
import { Alert, Pressable, ScrollView, View } from "react-native";
import { useSafeAreaInsets } from "react-native-safe-area-context";
import { serverShortcutUrl } from "../lib/deepLinks";
import { formatRoute, routeKind } from "../lib/pairing";
import { serverDisplayName, serverKeyOf, useAppState, useStore, type ServerConfig } from "../lib/store";
import { useTheme } from "../theme/ThemeProvider";
import { radius, TOUCH } from "../theme/tokens";
import { BrandMark } from "./BrandMark";
import { Icon } from "./Icon";
import { serverStatusTone } from "./ServerSwitcherSheet";
import { SettingsSheet } from "./SettingsSheet";
import { Button, IconButton, Menu, SectionLabel, T, ToastView, type MenuItem } from "./ui";

export function HomeLauncherScreen() {
  const { c } = useTheme();
  const insets = useSafeAreaInsets();
  const store = useStore();
  const state = useAppState();
  const [settingsOpen, setSettingsOpen] = useState(false);
  const [menuServer, setMenuServer] = useState<ServerConfig | null>(null);

  const connected = state.phase === "ready" && state.snapshot.connected;
  const connecting = state.phase === "connecting" || (state.phase === "ready" && !state.snapshot.connected && !state.connectError && !state.snapshot.terminalError);

  const openServer = (server: ServerConfig) => {
    void store.selectServer(serverKeyOf(server));
  };

  const copyShortcut = (server: ServerConfig) => {
    const link = serverShortcutUrl(server, state.servers);
    void Clipboard.setStringAsync(link).then(() => store.showToast("Copied Shortcut link"));
  };

  const confirmForget = (server: ServerConfig) => {
    const key = serverKeyOf(server);
    const label = serverDisplayName(server);
    Alert.alert("Forget server?", `Remove "${label}" from this device? You can pair it again later.`, [
      { text: "Cancel", style: "cancel" },
      {
        text: "Forget",
        style: "destructive",
        onPress: () => void store.forgetServer(key),
      },
    ]);
  };

  const menuItems = (server: ServerConfig): MenuItem[] => [
    { title: "Open", onPress: () => openServer(server) },
    {
      title: "Copy Shortcut link",
      detail: serverShortcutUrl(server, state.servers),
      onPress: () => copyShortcut(server),
    },
    {
      title: "Forget server",
      destructive: true,
      onPress: () => confirmForget(server),
    },
  ];

  return (
    <View style={{ flex: 1, backgroundColor: c.stage }}>
      <View
        style={{
          paddingTop: insets.top + 4,
          paddingHorizontal: 16,
          height: insets.top + 52,
          flexDirection: "row",
          alignItems: "center",
          justifyContent: "space-between",
          backgroundColor: c.shell,
          borderBottomWidth: 1,
          borderBottomColor: c.rule,
        }}
      >
        <View style={{ flexDirection: "row", alignItems: "center", gap: 8 }}>
          <BrandMark size={18} tone="brand" />
          <T variant="title">Helyx</T>
        </View>
        <IconButton name="gear" label="Settings" onPress={() => setSettingsOpen(true)} />
      </View>

      <ScrollView contentContainerStyle={{ paddingBottom: 24 }}>
        <SectionLabel right={<T variant="meta" tone="ink3">{`${state.servers.length} paired`}</T>}>
          Your apps
        </SectionLabel>

        <View style={{ flexDirection: "row", flexWrap: "wrap", paddingHorizontal: 16, gap: 12 }}>
          {state.servers.map((server) => {
            const key = serverKeyOf(server);
            const display = serverDisplayName(server);
            const isActive = state.server !== null && serverKeyOf(state.server) === key;
            const status = serverStatusTone(server, state.server, connected, connecting);
            const dotColor = status === "connected" ? c.addInk : status === "connecting" ? c.you : c.ink3;
            const statusText =
              status === "connected"
                ? "Connected"
                : status === "connecting"
                  ? "Connecting…"
                  : isActive && (state.connectError || state.snapshot.terminalError)
                    ? "Offline"
                    : "Standby";
            const primaryRoute = server.routes[0];
            const routeText = primaryRoute
              ? `${formatRoute(primaryRoute)} · ${routeKind(primaryRoute.host)}`
              : server.kind === "local"
                ? "Local server"
                : "Paired";

            return (
              <Pressable
                key={key}
                accessibilityRole="button"
                accessibilityLabel={`Open ${display}, ${statusText}`}
                onPress={() => openServer(server)}
                onLongPress={() => setMenuServer(server)}
                style={({ pressed }) => ({
                  width: "48%",
                  minWidth: 148,
                  flexGrow: 1,
                  borderRadius: radius.card,
                  backgroundColor: c.block,
                  borderWidth: 1,
                  borderColor: isActive ? c.addInk : c.rule,
                  padding: 14,
                  gap: 10,
                  opacity: pressed ? 0.88 : 1,
                })}
              >
                <View style={{ flexDirection: "row", alignItems: "center", justifyContent: "space-between" }}>
                  <View
                    style={{
                      width: 34,
                      height: 34,
                      borderRadius: 10,
                      backgroundColor: c.stage,
                      alignItems: "center",
                      justifyContent: "center",
                    }}
                  >
                    <Icon name="server" size={16} color={isActive ? c.ink : c.ink2} />
                  </View>
                  <View style={{ flexDirection: "row", alignItems: "center", gap: 6 }}>
                    <View style={{ width: 7, height: 7, borderRadius: 4, backgroundColor: dotColor }} />
                    <Pressable
                      accessibilityRole="button"
                      accessibilityLabel={`Options for ${display}`}
                      onPress={() => setMenuServer(server)}
                      hitSlop={8}
                      style={{ width: TOUCH - 16, height: TOUCH - 16, alignItems: "center", justifyContent: "center" }}
                    >
                      <Icon name="more" size={14} color={c.ink3} />
                    </Pressable>
                  </View>
                </View>

                <View style={{ gap: 2 }}>
                  <T variant="title" numberOfLines={2}>
                    {display}
                  </T>
                  <T variant="meta" tone="ink3" numberOfLines={1}>
                    {routeText}
                  </T>
                </View>

                <T variant="meta" tone={status === "connected" ? "ink2" : "ink3"}>
                  {statusText}
                </T>
              </Pressable>
            );
          })}
        </View>

        <View style={{ paddingHorizontal: 16, paddingTop: 18 }}>
          <T variant="meta" tone="ink3">
            Tip: long-press any app to copy its <T variant="code">helyx://server/…</T> link for an iOS Home Screen Shortcut.
          </T>
        </View>
      </ScrollView>

      <View
        style={{
          paddingHorizontal: 16,
          paddingTop: 10,
          paddingBottom: insets.bottom + 12,
          borderTopWidth: 1,
          borderTopColor: c.rule,
          backgroundColor: c.shell,
        }}
      >
        <Button
          label="Pair app"
          icon="plus"
          kind="ink"
          height={48}
          onPress={() => store.setAddServerOpen(true)}
        />
      </View>

      <Menu
        visible={menuServer !== null}
        onClose={() => setMenuServer(null)}
        title={menuServer ? serverDisplayName(menuServer) : undefined}
        items={menuServer ? menuItems(menuServer) : []}
      />
      <SettingsSheet visible={settingsOpen} onClose={() => setSettingsOpen(false)} />
      <ToastView
        toast={state.toast}
        onUndo={() => void store.undo()}
        onAction={(t) => void store.runToastAction(t.id)}
        onDismiss={() => store.dismissToast()}
        bottom={insets.bottom + 72}
      />
    </View>
  );
}
