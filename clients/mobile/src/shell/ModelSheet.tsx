// The Model and effort sheet: a search field that has focus, the provider
// row (with more than two providers) with each official logo, `Recent and
// pinned` by default, a pin of 44 pt on each row, and the effort bar at the
// foot. A tap on a model selects it and keeps the sheet open, so the person
// can set the effort in the same visit. The modes of a harness are not here.

import { useMemo, useState } from "react";
import { Pressable, ScrollView, View } from "react-native";
import { effortFor, findModel, formatContext, modelCatalog, pickerSections, providerEntries, RECENT_TAB, showRail, type ModelEntry } from "../lib/models";
import { useAppState, useStore } from "../lib/store";
import { useTheme } from "../theme/ThemeProvider";
import { ROW, TOUCH } from "../theme/tokens";
import { Icon } from "./Icon";
import { ProviderIcon } from "./ProviderIcon";
import { Button, Field, Rule, SectionLabel, Segmented, Sheet, T } from "./ui";

export function ModelSheet({
  visible,
  onClose,
  current,
  effort,
  onSelect,
}: {
  visible: boolean;
  onClose: () => void;
  current: string | null;
  effort: string | null;
  onSelect: (ref: string, effort: string | null) => void;
}) {
  const { c } = useTheme();
  const store = useStore();
  const state = useAppState();
  const [query, setQuery] = useState("");
  const [tab, setTab] = useState(RECENT_TAB);
  const catalog = useMemo(() => modelCatalog(state.snapshot.providers), [state.snapshot.providers]);
  const entries = useMemo(() => providerEntries(state.snapshot.providers), [state.snapshot.providers]);
  const rail = showRail(entries);
  const sections = pickerSections({ catalog, memory: state.modelMemory, query, tab, rail });
  const selected = findModel(catalog, current);
  const open = rail && !query.trim() && tab !== RECENT_TAB ? entries.find((e) => e.id === tab) : undefined;

  const choose = (m: ModelEntry) => onSelect(m.ref, effortFor(m, effort));

  return (
    <Sheet visible={visible} onClose={onClose} title="Model" ground="float" scroll={false} right={<Button label="Done" kind="ghost" onPress={onClose} />}>
      <View style={{ paddingHorizontal: 16, paddingBottom: 8 }}>
        <Field autoFocus value={query} onChangeText={setQuery} placeholder="Search models and providers" autoCapitalize="none" autoCorrect={false} accessibilityLabel="Search models" />
      </View>
      {rail && !query.trim() ? (
        <ScrollView horizontal showsHorizontalScrollIndicator={false} contentContainerStyle={{ paddingHorizontal: 12, gap: 4 }} style={{ flexGrow: 0 }}>
          {[{ id: RECENT_TAB, name: "Recent and pinned", count: null as number | null }, ...entries.map((e) => ({ id: e.id, name: e.name, count: e.count as number | null }))].map((p) => {
            const on = p.id === tab;
            return (
              <Pressable
                key={p.id}
                accessibilityRole="tab"
                accessibilityState={{ selected: on }}
                onPress={() => setTab(p.id)}
                style={{ minHeight: TOUCH, flexDirection: "row", alignItems: "center", gap: 6, paddingHorizontal: 10, borderRadius: 8, backgroundColor: on ? c.selectedF : "transparent" }}
              >
                {p.id === RECENT_TAB ? <Icon name="clock" size={14} /> : <ProviderIcon id={p.id} />}
                <T variant="label">{p.name}</T>
                {p.count !== null ? (
                  <T variant="meta" tone="ink3">
                    {p.count}
                  </T>
                ) : null}
              </Pressable>
            );
          })}
        </ScrollView>
      ) : null}
      {open ? (
        <T variant="meta" tone="ink3" style={{ paddingHorizontal: 16, paddingTop: 8 }}>
          {`${open.name} · ${open.billing}`}
        </T>
      ) : null}
      <ScrollView style={{ flex: 1 }} keyboardShouldPersistTaps="handled" contentContainerStyle={{ paddingBottom: 12 }}>
        {sections.map((s) => (
          <View key={s.label ?? "all"}>
            {s.label ? <SectionLabel>{s.label}</SectionLabel> : null}
            {s.models.map((m, i) => {
              const isCurrent = m.ref === selected?.ref;
              const pinned = state.modelMemory.pinned.includes(m.ref);
              const meta = [m.context ? formatContext(m.context) : null, s.showProvider ? m.providerName : null].filter(Boolean).join(" · ");
              return (
                <View key={m.ref}>
                  {i > 0 ? <Rule /> : null}
                  <View style={{ minHeight: ROW, flexDirection: "row", alignItems: "center", paddingLeft: 12 }}>
                    <Pressable accessibilityRole="button" accessibilityState={{ selected: isCurrent }} onPress={() => choose(m)} style={{ flex: 1, minHeight: ROW, flexDirection: "row", alignItems: "center", gap: 8 }}>
                      <View style={{ width: 16 }}>{isCurrent ? <Icon name="check" /> : null}</View>
                      <T variant="ui" style={{ flexShrink: 1 }} numberOfLines={1}>
                        {m.name}
                      </T>
                      <T variant="meta" tone="ink3" numberOfLines={1}>
                        {meta}
                      </T>
                    </Pressable>
                    <Pressable accessibilityRole="button" accessibilityLabel={pinned ? `Unpin ${m.name}` : `Pin ${m.name}`} onPress={() => store.togglePinnedModel(m.ref)} style={{ width: TOUCH, height: TOUCH, alignItems: "center", justifyContent: "center" }}>
                      <Icon name="pin" size={14} color={pinned ? c.ink : c.ink3} filled={pinned} />
                    </Pressable>
                  </View>
                </View>
              );
            })}
          </View>
        ))}
        {sections.length === 0 ? (
          <T variant="ui" tone="ink3" style={{ padding: 16 }}>
            {query.trim() ? "No model matches this search." : "Pick a provider above, or search."}
          </T>
        ) : null}
      </ScrollView>
      {selected && selected.efforts.length ? (
        <View style={{ paddingHorizontal: 16, paddingTop: 8, gap: 6 }}>
          <T variant="label" tone="ink3">
            Effort
          </T>
          <Segmented value={effortFor(selected, effort) ?? ""} options={selected.efforts.map((e) => ({ value: e, label: e[0].toUpperCase() + e.slice(1) }))} onChange={(e) => onSelect(selected.ref, e)} />
        </View>
      ) : null}
    </Sheet>
  );
}
