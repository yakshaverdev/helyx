// The gate. It shows while the phone holds no paired server: the Inky
// mark, Scan QR code at the foot, a field to paste a `helyx://pair` link, the
// routes of the link, and the fallback of a local server address.

import * as Clipboard from "expo-clipboard";
import { useMemo, useState } from "react";
import { KeyboardAvoidingView, Platform, ScrollView, View } from "react-native";
import { useSafeAreaInsets } from "react-native-safe-area-context";
import { formatRoute, formatRouteKinds, parsePairLink, splitAddress } from "../lib/pairing";
import { useAppState, useStore } from "../lib/store";
import type { Route } from "../lib/types";
import { useTheme } from "../theme/ThemeProvider";
import { radius } from "../theme/tokens";
import { BrandMark } from "./BrandMark";
import { ScanView } from "./ScanView";
import { Button, Field, IconButton, Rule, SectionLabel, T } from "./ui";

export function PairingScreen({
  onCancel,
  onPaired,
}: {
  onCancel?: () => void;
  onPaired?: () => void;
} = {}) {
  const { c } = useTheme();
  const store = useStore();
  const state = useAppState();
  const insets = useSafeAreaInsets();
  const [scanning, setScanning] = useState(false);
  const [link, setLink] = useState("");
  const [label, setLabel] = useState("");
  const [extra, setExtra] = useState("");
  const [local, setLocal] = useState(false);
  const [address, setAddress] = useState("");
  const [port, setPort] = useState("7878");
  const [token, setToken] = useState("");

  const parsed = useMemo(() => (link.trim() ? parsePairLink(link) : null), [link]);
  const extraRoute = splitAddress(extra.trim());
  const routes: Route[] = parsed?.ok ? [{ host: parsed.value.host, port: parsed.value.port }, ...parsed.value.routes, ...(extraRoute ? [extraRoute] : [])] : [];
  const connecting = state.phase === "connecting";
  const shownError = onCancel ? state.pairError : (state.pairError ?? state.connectError);

  const pair = (text: string) => {
    setLink(text);
    void store.pair(text, extraRoute ? [extraRoute] : [], label.trim() || undefined).then((ok) => {
      if (ok) onPaired?.();
    });
  };

  const connectLocalServer = () => {
    void store.connectLocal(address, Number(port) || 0, token, [], label.trim() || undefined).then((ok) => {
      if (ok) onPaired?.();
    });
  };

  const routeState = (i: number) => (connecting ? (i === 0 ? "Trying" : "Standby") : "Standby");

  return (
    <View style={{ flex: 1, backgroundColor: c.stage }}>
      {onCancel ? (
        <View
          style={{
            paddingTop: insets.top + 4,
            paddingHorizontal: 14,
            height: insets.top + 52,
            flexDirection: "row",
            alignItems: "center",
            justifyContent: "space-between",
            backgroundColor: c.shell,
            borderBottomWidth: 1,
            borderBottomColor: c.rule,
          }}
        >
          <T variant="title">Pair another app</T>
          <IconButton name="close" label="Close" onPress={onCancel} />
        </View>
      ) : null}
      <KeyboardAvoidingView style={{ flex: 1 }} behavior={Platform.OS === "ios" ? "padding" : undefined}>
        <ScrollView contentContainerStyle={{ paddingTop: onCancel ? 24 : insets.top + 48, paddingHorizontal: 24, paddingBottom: 24 }} keyboardShouldPersistTaps="handled">
          {!onCancel ? (
            <>
              <BrandMark size={40} tone="ink" />
              <View style={{ flexDirection: "row", marginTop: 16 }}>
                <T variant="title">Helyx</T>
              </View>
            </>
          ) : null}
          <T variant="heading" style={{ marginTop: onCancel ? 0 : 20 }} accessibilityRole="header">
            {onCancel ? "Add a paired server" : "Pair with your server"}
          </T>
          <T variant="body" tone="ink2" style={{ marginTop: 8 }}>
            Run <T variant="code">helyx dev --public</T> and open Desktop Settings → Servers &amp; Devices (or run <T variant="code">helyx pair --client phone</T> for Helyx Code), then scan the pairing QR code.
          </T>
          <View style={{ alignSelf: "flex-start", marginTop: 12, paddingHorizontal: 8, paddingVertical: 4, borderRadius: 7, backgroundColor: c.block }}>
            <T variant="meta" tone="ink3">
              One link carries each route: LAN · Tailscale
            </T>
          </View>

          <SectionLabel>Paste a pairing link</SectionLabel>
          <View style={{ flexDirection: "row", gap: 8 }}>
            <Field
              mono
              value={link}
              onChangeText={setLink}
              placeholder="helyx://pair?link=…"
              autoCapitalize="none"
              autoCorrect={false}
              style={{ flex: 1 }}
              accessibilityLabel="Pairing link"
            />
            <Button
              label="Paste"
              icon="paste"
              onPress={async () => {
                const text = await Clipboard.getStringAsync();
                if (text) setLink(text.trim());
              }}
            />
          </View>
          {parsed && !parsed.ok ? (
            <T variant="meta" tone="delInk" style={{ marginTop: 6 }}>
              {parsed.reason}
            </T>
          ) : null}

          {routes.length ? (
            <View style={{ marginTop: 16 }}>
              <T variant="label" tone="ink3">
                {parsed?.ok ? `${parsed.value.name} · ${formatRouteKinds(routes)}` : ""}
              </T>
              <View style={{ marginTop: 6, borderRadius: radius.card, backgroundColor: c.block }}>
                {routes.map((r, i) => (
                  <View key={formatRoute(r)}>
                    {i > 0 ? <Rule /> : null}
                    <View style={{ minHeight: 44, flexDirection: "row", alignItems: "center", paddingHorizontal: 12 }}>
                      <T variant="mono" style={{ flex: 1 }}>
                        {formatRoute(r)}
                      </T>
                      <T variant="meta" tone="ink3">
                        {routeState(i)}
                      </T>
                    </View>
                  </View>
                ))}
              </View>
              <Field
                value={label}
                onChangeText={setLabel}
                placeholder="App name (optional, e.g. Fieldnotes)"
                autoCapitalize="words"
                style={{ marginTop: 8 }}
                accessibilityLabel="App name"
              />
              <Field
                mono
                value={extra}
                onChangeText={setExtra}
                placeholder="Add a route: 100.101.7.3:7878"
                autoCapitalize="none"
                autoCorrect={false}
                style={{ marginTop: 8 }}
                accessibilityLabel="Another route"
              />
              <Button label={connecting ? "Pairing…" : "Pair"} kind="ink" disabled={connecting || !parsed?.ok} onPress={() => pair(link)} style={{ marginTop: 12 }} />
            </View>
          ) : null}

          {shownError ? (
            <T variant="ui" tone="delInk" style={{ marginTop: 12 }}>
              {shownError}
            </T>
          ) : null}

          <View style={{ marginTop: 24 }}>
            <Button label="Use a local server address" kind="ghost" onPress={() => setLocal((v) => !v)} style={{ alignSelf: "flex-start", paddingHorizontal: 0 }} />
            {local ? (
              <View style={{ gap: 8 }}>
                <View style={{ flexDirection: "row", gap: 8 }}>
                  <Field mono value={address} onChangeText={setAddress} placeholder="127.0.0.1" autoCapitalize="none" autoCorrect={false} keyboardType="numbers-and-punctuation" style={{ flex: 1 }} accessibilityLabel="Server address" />
                  <Field mono value={port} onChangeText={setPort} placeholder="7878" keyboardType="number-pad" style={{ width: 96 }} accessibilityLabel="Server port" />
                </View>
                <Field mono value={token} onChangeText={setToken} placeholder="Server token" secureTextEntry autoCapitalize="none" autoCorrect={false} accessibilityLabel="Server token" />
                <Button label="Connect" kind="quiet" disabled={connecting || !address.trim() || !token.trim()} onPress={connectLocalServer} />
              </View>
            ) : null}
          </View>
        </ScrollView>
        <View style={{ paddingHorizontal: 24, paddingBottom: insets.bottom + 12, paddingTop: 8 }}>
          <Button label="Scan QR code" icon="camera" kind="ink" height={50} onPress={() => setScanning(true)} accessibilityLabel="Scan QR code" />
        </View>
      </KeyboardAvoidingView>
      <ScanView
        visible={scanning}
        inline={Boolean(onCancel)}
        onClose={() => setScanning(false)}
        onScan={(data) => {
          setScanning(false);
          pair(data);
        }}
      />
    </View>
  );
}
