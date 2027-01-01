// Multi-server App Switcher sheet and dismissible Add Server modal.
// Uses calm DESIGN.md tokens and lets users switch paired servers, copy
// `helyx://server/<name>` Shortcut links, forget a server, or pair another app.

import * as Clipboard from "expo-clipboard";
import { useRef } from "react";
import { Alert, Modal, Pressable, View } from "react-native";
import { GestureHandlerRootView } from "react-native-gesture-handler";
import { serverShortcutUrl } from "../lib/deepLinks";
import { useOta } from "../lib/otaRuntime";
import { formatRoute, routeKind } from "../lib/pairing";
import { serverDisplayName, serverKeyOf, useAppState, useStore, type ServerConfig } from "../lib/store";
import { useTheme } from "../theme/ThemeProvider";
import { radius, TOUCH } from "../theme/tokens";
import { Icon } from "./Icon";
import { PairingScreen } from "./PairingScreen";
import { Button, IconButton, Rule, SectionLabel, Sheet, T } from "./ui";

export function serverStatusTone(
  server: ServerConfig,
  activeServer: ServerConfig | null,
  connected: boolean,
  connecting: boolean,
): "connected" | "connecting" | "standby" {
  if (!activeServer || serverKeyOf(server) !== serverKeyOf(activeServer)) return "standby";
  if (connected) return "connected";
  if (connecting) return "connecting";
  return "standby";
}

export function ServerSwitcherSheet({ visible, onClose }: { visible: boolean; onClose: () => void }) {
  const { c } = useTheme();
  const store = useStore();
  const state = useAppState();
  const ota = useOta();
  const openAddAfterDismiss = useRef(false);
  const connected = state.phase === "ready" && state.snapshot.connected;
  const connecting = state.phase === "connecting" || (state.phase === "ready" && !state.snapshot.connected && !state.connectError && !state.snapshot.terminalError);

  const select = (key: string) => {
    onClose();
    void store.selectServer(key);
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
        onPress: () => {
          onClose();
          void store.forgetServer(key);
        },
      },
    ]);
  };

  return (
    <Sheet
      visible={visible}
      onClose={onClose}
      onDismiss={() => {
        if (openAddAfterDismiss.current) {
          openAddAfterDismiss.current = false;
          store.setAddServerOpen(true);
        }
      }}
      ground="stage"
      title="Switch app"
    >
      <SectionLabel>Paired servers</SectionLabel>
      <View style={{ marginHorizontal: 16, borderRadius: radius.card, backgroundColor: c.block, overflow: "hidden" }}>
        {state.servers.map((s, i) => {
          const key = serverKeyOf(s);
          const display = serverDisplayName(s);
          const isActive = state.server !== null && serverKeyOf(state.server) === key;
          const status = serverStatusTone(s, state.server, connected, connecting);
          const dotColor = status === "connected" ? c.addInk : status === "connecting" ? c.you : c.ink3;
          const primaryRoute = s.routes[0];
          const routeLabel = primaryRoute
            ? `${formatRoute(primaryRoute)} · ${routeKind(primaryRoute.host)}`
            : s.kind === "local"
              ? "Local server"
              : "Paired server";

          return (
            <View key={key}>
              {i > 0 ? <Rule /> : null}
              <View style={{ flexDirection: "row", alignItems: "center", minHeight: TOUCH + 12, paddingLeft: 14, paddingRight: 6, gap: 10 }}>
                <Pressable
                  accessibilityRole="button"
                  accessibilityLabel={`Switch to ${display}`}
                  accessibilityState={{ selected: isActive }}
                  onPress={() => select(key)}
                  style={{ flex: 1, flexDirection: "row", alignItems: "center", paddingVertical: 10, gap: 10 }}
                >
                  <View style={{ width: 8, height: 8, borderRadius: 4, backgroundColor: dotColor }} />
                  <View style={{ flex: 1 }}>
                    <T variant="ui" numberOfLines={1} style={{ fontWeight: isActive ? "600" : "400" }}>
                      {display}
                    </T>
                    <T variant="meta" tone="ink3" numberOfLines={1}>
                      {routeLabel}
                    </T>
                  </View>
                  {isActive ? <Icon name="check" size={16} color={c.addInk} /> : null}
                </Pressable>
                <IconButton
                  name="link"
                  label={`Copy Shortcut link for ${display}`}
                  color={c.ink3}
                  onPress={() => copyShortcut(s)}
                />
                <IconButton
                  name="close"
                  label={`Forget ${display}`}
                  color={c.ink3}
                  onPress={() => confirmForget(s)}
                />
              </View>
            </View>
          );
        })}
      </View>

      <View style={{ paddingHorizontal: 16, paddingTop: 16, gap: 8 }}>
        <Button
          label="Pair another app"
          icon="plus"
          kind="ink"
          onPress={() => {
            openAddAfterDismiss.current = true;
            onClose();
          }}
        />
        {!ota?.boot.safeMode && state.servers.length >= 2 ? (
          <Button
            label="Open Home launcher"
            icon="server"
            kind="quiet"
            onPress={() => {
              onClose();
              store.setLauncherOpen(true);
            }}
          />
        ) : null}
      </View>
    </Sheet>
  );
}

/** Full-screen dismissible modal for pairing an additional server while keeping existing servers intact. */
export function AddServerModal() {
  const store = useStore();
  const state = useAppState();
  const visible = state.addServerOpen && state.phase !== "unpaired";
  const close = () => store.setAddServerOpen(false);

  return (
    <Modal visible={visible} onRequestClose={close} animationType="slide" presentationStyle="fullScreen">
      <GestureHandlerRootView style={{ flex: 1 }}>
        <PairingScreen onCancel={close} onPaired={close} />
      </GestureHandlerRootView>
    </Modal>
  );
}
