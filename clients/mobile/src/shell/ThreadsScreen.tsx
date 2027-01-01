// The root screen: `Threads`. `Needs you` first across all groups, then the
// groups of the product (or `Working` and `Idle` in the bare shell), then
// `Snoozed` and `Settled`, collapsed. Swipe right pins, swipe left shows
// Snooze and Settle, and each triage action shows the Undo toast. The search
// field and New thread sit at the foot, in reach of the thumb.

import { useEffect, useMemo, useRef, useState } from "react";
import { KeyboardAvoidingView, Platform, Pressable, RefreshControl, ScrollView, TextInput, View } from "react-native";
import Swipeable, { SwipeDirection, type SwipeableMethods } from "react-native-gesture-handler/ReanimatedSwipeable";
import { useSafeAreaInsets } from "react-native-safe-area-context";
import { attentionOf, filterThreads, relativeTime, sections, tomorrowAtNine, type Thread, type ThreadGroup } from "../lib/attention";
import { haptic } from "../lib/haptics";
import { routeBadge } from "../lib/pairing";
import { useAppState, useStore } from "../lib/store";
import type { OrganizeAction } from "../lib/types";
import { useTheme } from "../theme/ThemeProvider";
import { ROW, TOUCH, type as typeRoles } from "../theme/tokens";
import { groupingOf, useProducts, type Product } from "./contributions";
import { Icon } from "./Icon";
import { AttentionMark } from "./Marks";
import { NewThreadSheet } from "./NewThreadSheet";
import { ServerSwitcherSheet } from "./ServerSwitcherSheet";
import { SettingsSheet } from "./SettingsSheet";
import { Menu, SectionLabel, T, ToastView, type MenuItem } from "./ui";
import { useNow } from "./useNow";

const HOUR = 3600;

export function ThreadsScreen({
  navigation,
  onClose,
  onRequestAddServer,
  onRequestLauncher,
}: {
  navigation: { navigate: (screen: "Thread", params: { id: string }) => void };
  onClose?: () => void;
  onRequestAddServer?: () => void;
  onRequestLauncher?: () => void;
}) {
  const { c } = useTheme();
  const store = useStore();
  const state = useAppState();
  const products = useProducts();
  const insets = useSafeAreaInsets();
  const now = useNow(30_000);
  const nowSeconds = Math.floor(now / 1000);
  const [query, setQuery] = useState("");
  const [sheet, setSheet] = useState<null | { kind: "new"; cwd: string | null } | { kind: "settings" } | { kind: "switcher" }>(null);
  const [collapsed, setCollapsed] = useState<{ [key: string]: boolean }>({ snoozed: true, settled: true });
  const [menuFor, setMenuFor] = useState<Thread | null>(null);
  const [refreshing, setRefreshing] = useState(false);

  const threads = useMemo(() => store.threads(), [store, state.snapshot, state.optimistic]);
  const s = useMemo(() => sections(filterThreads(threads, query), nowSeconds, groupingOf(products)), [threads, query, nowSeconds, products]);

  // After 250 ms with no key, the search goes to the server.
  useEffect(() => {
    const timer = setTimeout(() => void store.search(query), 250);
    return () => clearTimeout(timer);
  }, [query, store]);

  // A handoff draft opens a new thread with its prompt.
  useEffect(() => {
    if (state.handoff) setSheet({ kind: "new", cwd: null });
  }, [state.handoff]);

  const open = (id: string) => {
    void store.openThread(id);
    navigation.navigate("Thread", { id });
  };

  const organize = (t: Thread, action: OrganizeAction, label: string) => void store.organize(t.id, action, label);

  const server = state.server;
  const connected = state.snapshot.recordsFeed || state.snapshot.providers.length > 0 || state.snapshot.live.length > 0;
  const activeRoute = server ? server.routes.find((r) => state.snapshot.line.includes(r.host)) ?? server.routes[0] : null;
  const badge = routeBadge(server?.name ?? "", activeRoute, connected);

  const menuItems = (t: Thread): MenuItem[] => [
    t.inbox.pinned ? { title: "Unpin", onPress: () => organize(t, { type: "unpin" }, "Thread unpinned") } : { title: "Pin", onPress: () => organize(t, { type: "pin" }, "Thread pinned") },
    { title: "Snooze 1 hour", onPress: () => organize(t, { type: "snooze", until: nowSeconds + HOUR }, "Thread snoozed") },
    { title: "Snooze until tomorrow", detail: "Tomorrow, 9:00", onPress: () => organize(t, { type: "snooze", until: tomorrowAtNine(new Date(now)) }, "Thread snoozed") },
    { title: "Snooze until next week", onPress: () => organize(t, { type: "snooze", until: tomorrowAtNine(new Date(now + 6 * 86_400_000)) }, "Thread snoozed") },
    { title: "Settle", onPress: () => organize(t, { type: "settle" }, "Thread settled") },
    { title: "Archive", detail: "It stays in search.", onPress: () => organize(t, { type: "archive" }, "Thread archived") },
  ];

  const row = (t: Thread, group: ThreadGroup | null) => (
    <ThreadRow
      key={t.id}
      thread={t}
      nowSeconds={nowSeconds}
      facet={facetOf(products, t, state)}
      project={group === null && attentionOf(t) === "needs" ? t.project : null}
      onPress={() => open(t.id)}
      onLongPress={() => setMenuFor(t)}
      onPin={() => organize(t, { type: t.inbox.pinned ? "unpin" : "pin" }, t.inbox.pinned ? "Thread unpinned" : "Thread pinned")}
      onSnooze={() => organize(t, { type: "snooze", until: tomorrowAtNine(new Date(now)) }, "Thread snoozed")}
      onSettle={() => organize(t, { type: "settle" }, "Thread settled")}
    />
  );

  const toggle = (key: string) => setCollapsed((v) => ({ ...v, [key]: !v[key] }));
  const hits = query.trim() && state.searchHits ? state.searchHits.filter((h) => !s.needs.concat(...s.groups.map((g) => g.threads)).some((t) => t.id === h.id)) : [];
  const empty = !s.needs.length && !s.groups.length && !s.snoozed.length && !s.settled.length;

  return (
    <View style={{ flex: 1, backgroundColor: c.shell }}>
      <View style={{ paddingTop: insets.top + 8, paddingHorizontal: 16, paddingBottom: 4, flexDirection: "row", alignItems: "center" }}>
        <T variant="heading" style={{ flex: 1 }} accessibilityRole="header">
          Threads
        </T>
        <Pressable
          accessibilityRole="button"
          accessibilityLabel={state.servers.length >= 2 && !onClose ? `Switch app: ${badge}` : `Server: ${badge}`}
          onPress={() => setSheet({ kind: state.servers.length >= 2 && !onClose ? "switcher" : "settings" })}
          style={{ minHeight: TOUCH, flexDirection: "row", alignItems: "center", gap: 4, paddingHorizontal: 6 }}
        >
          <T variant="meta" tone="ink3">
            {badge}
          </T>
          {state.servers.length >= 2 && !onClose ? <Icon name="chevronDown" size={12} color={c.ink3} /> : null}
        </Pressable>
        <Pressable accessibilityRole="button" accessibilityLabel="Settings" onPress={() => setSheet({ kind: "settings" })} style={{ width: TOUCH, height: TOUCH, alignItems: "center", justifyContent: "center", marginRight: onClose ? 0 : -10 }}>
          <Icon name="gear" />
        </Pressable>
        {onClose ? (
          <Pressable accessibilityRole="button" accessibilityLabel="Close chat" onPress={onClose} style={{ width: TOUCH, height: TOUCH, alignItems: "center", justifyContent: "center", marginRight: -10 }}>
            <Icon name="close" />
          </Pressable>
        ) : null}
      </View>

      <KeyboardAvoidingView style={{ flex: 1 }} behavior={Platform.OS === "ios" ? "padding" : undefined}>
        <ScrollView
          keyboardShouldPersistTaps="handled"
          keyboardDismissMode="on-drag"
          contentContainerStyle={{ paddingBottom: 24 }}
          refreshControl={
            <RefreshControl
              refreshing={refreshing}
              tintColor={c.ink3}
              onRefresh={() => {
                setRefreshing(true);
                void store.bridge.liveSessions().finally(() => setTimeout(() => setRefreshing(false), 400));
              }}
            />
          }
        >
          {s.needs.length ? (
            <View>
              <SectionLabel tone="youInk" right={<T variant="meta" tone="youInk">{s.needs.length}</T>}>
                Needs you
              </SectionLabel>
              {s.needs.map((t) => row(t, null))}
            </View>
          ) : null}

          {s.groups.map((g) => (
            <View key={g.key}>
              <View style={{ minHeight: TOUCH, flexDirection: "row", alignItems: "center", paddingLeft: 10, paddingRight: 4, marginTop: 8 }}>
                <Pressable accessibilityRole="button" accessibilityState={{ expanded: !collapsed[g.key] }} onPress={() => toggle(g.key)} style={{ flex: 1, minHeight: TOUCH, flexDirection: "row", alignItems: "center", gap: 6 }}>
                  <Icon name={collapsed[g.key] ? "chevronRight" : "chevronDown"} size={14} color={c.ink3} />
                  <T variant="label" tone="ink2">
                    {g.label}
                  </T>
                </Pressable>
                {g.cwd ? (
                  <Pressable accessibilityRole="button" accessibilityLabel={`New thread in ${g.label}`} onPress={() => setSheet({ kind: "new", cwd: g.cwd })} style={{ width: TOUCH, height: TOUCH, alignItems: "center", justifyContent: "center" }}>
                    <Icon name="plus" size={14} color={c.ink3} />
                  </Pressable>
                ) : null}
              </View>
              {collapsed[g.key] ? null : g.threads.map((t) => row(t, g))}
            </View>
          ))}

          {hits.length ? (
            <View>
              <SectionLabel>From search</SectionLabel>
              {hits.map((h) => (
                <Pressable key={h.id} accessibilityRole="button" onPress={() => open(h.id)} style={({ pressed }) => ({ paddingHorizontal: 16, paddingVertical: 8, minHeight: ROW, backgroundColor: pressed ? c.hover : "transparent" })}>
                  <T variant="ui" numberOfLines={1}>
                    {threads.find((t) => t.id === h.id)?.title ?? h.id}
                  </T>
                  <T variant="meta" tone="ink3" numberOfLines={1}>
                    {h.snippet}
                  </T>
                </Pressable>
              ))}
            </View>
          ) : null}

          {(
            [
              ["snoozed", "Snoozed", s.snoozed],
              ["settled", "Settled", s.settled],
            ] as const
          ).map(([key, label, list]) =>
            list.length ? (
              <View key={key}>
                <Pressable accessibilityRole="button" accessibilityState={{ expanded: !collapsed[key] }} onPress={() => toggle(key)} style={{ minHeight: TOUCH, flexDirection: "row", alignItems: "center", gap: 6, paddingHorizontal: 10, marginTop: 8 }}>
                  <Icon name={collapsed[key] ? "chevronRight" : "chevronDown"} size={14} color={c.ink3} />
                  <T variant="label" tone="ink3">
                    {label}
                  </T>
                  <T variant="meta" tone="ink3">
                    {list.length}
                  </T>
                </Pressable>
                {collapsed[key] ? null : list.map((t) => row(t, null))}
              </View>
            ) : null,
          )}

          {empty ? (
            <T variant="ui" tone="ink3" style={{ paddingHorizontal: 16, paddingTop: 24 }}>
              {query.trim() ? "No thread matches this search." : state.phase === "connecting" ? "Connecting to the server." : "No threads yet. Start one with the plus button."}
            </T>
          ) : null}
        </ScrollView>

        <View style={{ flexDirection: "row", gap: 8, paddingHorizontal: 12, paddingTop: 8, paddingBottom: insets.bottom + 8, backgroundColor: c.shell }}>
          <View style={{ flex: 1, flexDirection: "row", alignItems: "center", height: TOUCH, borderRadius: 10, backgroundColor: c.hover, paddingHorizontal: 12, gap: 8 }}>
            <Icon name="search" color={c.ink3} />
            <TextInput
              value={query}
              onChangeText={setQuery}
              placeholder="Search threads"
              placeholderTextColor={c.ink3}
              selectionColor={c.you}
              cursorColor={c.you}
              returnKeyType="search"
              accessibilityLabel="Search threads"
              style={[typeRoles.body, { flex: 1, color: c.ink, paddingVertical: 0 }]}
            />
          </View>
          <Pressable accessibilityRole="button" accessibilityLabel="New thread" onPress={() => setSheet({ kind: "new", cwd: null })} style={({ pressed }) => ({ width: TOUCH, height: TOUCH, borderRadius: 10, backgroundColor: c.ink, alignItems: "center", justifyContent: "center", opacity: pressed ? 0.85 : 1 })}>
            <Icon name="plus" color={c.onInk} />
          </Pressable>
        </View>
      </KeyboardAvoidingView>

      <ToastView toast={state.toast} bottom={insets.bottom + 64} onUndo={() => store.undo()} onAction={(t) => store.runToastAction(t.id)} onDismiss={() => store.dismissToast()} />
      <Menu visible={menuFor !== null} onClose={() => setMenuFor(null)} title={menuFor?.title} items={menuFor ? menuItems(menuFor) : []} />
      <NewThreadSheet
        visible={sheet?.kind === "new"}
        cwd={sheet?.kind === "new" ? sheet.cwd : null}
        onClose={() => {
          setSheet(null);
          store.clearHandoff();
        }}
        onStarted={(id) => {
          setSheet(null);
          navigation.navigate("Thread", { id });
        }}
      />
      <ServerSwitcherSheet visible={sheet?.kind === "switcher"} onClose={() => setSheet(null)} />
      <SettingsSheet
        visible={sheet?.kind === "settings"}
        onClose={() => setSheet(null)}
        onRequestAddServer={onRequestAddServer}
        onRequestLauncher={onRequestLauncher}
      />
    </View>
  );
}

function facetOf(products: Product[], t: Thread, state: ReturnType<typeof useAppState>): string | null {
  for (const p of products) {
    const facet = p.rowFacet?.(t, state);
    if (facet) return facet;
  }
  return null;
}

/** A 48 pt row: the mark column, the title, then the time. Swipe actions have no hue. */
function ThreadRow({
  thread,
  nowSeconds,
  facet,
  project,
  onPress,
  onLongPress,
  onPin,
  onSnooze,
  onSettle,
}: {
  thread: Thread;
  nowSeconds: number;
  facet: string | null;
  project: string | null;
  onPress: () => void;
  onLongPress: () => void;
  onPin: () => void;
  onSnooze: () => void;
  onSettle: () => void;
}) {
  const { c } = useTheme();
  const ref = useRef<SwipeableMethods>(null);
  const attention = attentionOf(thread);
  const action = (label: string, run: () => void, icon?: "pin") => (
    <Pressable
      accessibilityRole="button"
      accessibilityLabel={label}
      onPress={() => {
        ref.current?.close();
        run();
      }}
      style={{ width: 84, alignItems: "center", justifyContent: "center", backgroundColor: c.selected, gap: 2 }}
    >
      {icon ? <Icon name={icon} filled={thread.inbox.pinned} /> : null}
      <T variant="label">{label}</T>
    </Pressable>
  );
  return (
    <Swipeable
      ref={ref}
      friction={1.6}
      leftThreshold={72}
      rightThreshold={56}
      overshootLeft={false}
      onSwipeableWillOpen={() => haptic.light()}
      onSwipeableOpen={(direction) => {
        if (direction === SwipeDirection.RIGHT) {
          onPin();
          ref.current?.close();
        }
      }}
      renderLeftActions={() => action(thread.inbox.pinned ? "Unpin" : "Pin", onPin, "pin")}
      renderRightActions={() => (
        <View style={{ flexDirection: "row" }}>
          {action("Snooze", onSnooze)}
          {action("Settle", onSettle)}
        </View>
      )}
    >
      <Pressable
        accessibilityRole="button"
        accessibilityLabel={`${thread.title}${attention === "needs" ? ", your move" : attention === "working" ? ", working" : ""}`}
        accessibilityActions={[{ name: "pin", label: thread.inbox.pinned ? "Unpin" : "Pin" }, { name: "snooze", label: "Snooze" }, { name: "settle", label: "Settle" }]}
        onAccessibilityAction={(e) => (e.nativeEvent.actionName === "pin" ? onPin() : e.nativeEvent.actionName === "snooze" ? onSnooze() : onSettle())}
        onPress={onPress}
        onLongPress={onLongPress}
        style={({ pressed }) => ({ minHeight: ROW, paddingLeft: 12, paddingRight: 16, justifyContent: "center", backgroundColor: pressed ? c.hover : c.shell })}
      >
        <View style={{ flexDirection: "row", alignItems: "center", gap: 8 }}>
          <AttentionMark attention={attention} />
          <T variant="ui" numberOfLines={1} style={{ flex: 1, fontFamily: attention === "needs" || thread.inbox.unread ? typeRoles.label.fontFamily : typeRoles.ui.fontFamily }}>
            {thread.title}
          </T>
          {project ? (
            <T variant="meta" tone="ink3" numberOfLines={1} style={{ maxWidth: 110 }}>
              {project}
            </T>
          ) : null}
          {thread.inbox.pinned ? <Icon name="pin" size={12} color={c.ink3} filled /> : null}
          <T variant="meta" tone="ink3">
            {relativeTime(thread.activeAt, nowSeconds)}
          </T>
        </View>
        {facet ? (
          <T variant="mono" tone="ink3" numberOfLines={1} style={{ marginLeft: 22, marginTop: -2 }}>
            {facet}
          </T>
        ) : null}
      </Pressable>
    </Swipeable>
  );
}
