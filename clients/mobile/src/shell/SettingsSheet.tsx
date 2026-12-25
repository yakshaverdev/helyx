// Settings: General, Appearance, Providers, Server and pairing, then the
// group of the product. A row has one title, one sentence, and one control.
// A `rule` line divides rows. There is no `More` or `Advanced` page.

import Constants from "expo-constants";
import type { ReactNode } from "react";
import { View } from "react-native";
import pkg from "../../package.json";
import { providerStates } from "../lib/models";
import { formatRoute, routeKind } from "../lib/pairing";
import { useAppState, useStore, type Appearance } from "../lib/store";
import { useTheme } from "../theme/ThemeProvider";
import { radius } from "../theme/tokens";
import { BrandMark } from "./BrandMark";
import { useProducts, type ShellContext } from "./contributions";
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

export function SettingsSheet({ visible, onClose }: { visible: boolean; onClose: () => void }) {
  const store = useStore();
  const state = useAppState();
  const products = useProducts();
  const ctx: ShellContext = { store, state, thread: null };
  const server = state.server;
  const providers = providerStates(state.snapshot.providers);
  const version = Constants.expoConfig?.version ?? pkg.version;
  const ProductSettings = products.find((p) => p.Settings)?.Settings;

  return (
    <Sheet
      visible={visible}
      onClose={onClose}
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
        <SettingRow first title={server?.name ?? "No server"} sentence={server?.kind === "paired" ? `Paired ${new Date(server.pairedAt * 1000).toLocaleDateString()}` : server ? "Local server" : undefined} />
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
        <Rule />
        <View style={{ flexDirection: "row", gap: 8, padding: 10 }}>
          <Button
            label="Pair again"
            kind="quiet"
            style={{ flex: 1 }}
            onPress={() => {
              onClose();
              void store.forget();
            }}
          />
        </View>
      </Group>

      {ProductSettings ? <ProductSettings ctx={ctx} /> : null}
    </Sheet>
  );
}
