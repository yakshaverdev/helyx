// A thread: the bar in `shell` with the title and the whose-move signal, the
// pills of the product and `···`, then the stage in `stage` with 12 pt top
// corners: the transcript, the ask card when an ask is open, and the
// composer, which rises with the keyboard.

import { useEffect, useMemo, useRef, useState } from "react";
import { KeyboardAvoidingView, Platform, Pressable, ScrollView, View, type ScrollViewInstance } from "react-native";
import { useSafeAreaInsets } from "react-native-safe-area-context";
import { attentionOf, formatDuration, tomorrowAtNine } from "../lib/attention";
import { findModel, modelCatalog } from "../lib/models";
import { useAppState, useStore } from "../lib/store";
import { foldTranscript } from "../lib/transcript";
import { useTheme } from "../theme/ThemeProvider";
import { radius, TOUCH } from "../theme/tokens";
import { AsideSheet } from "./AsideSheet";
import { AskCard } from "./AskCard";
import { Composer } from "./Composer";
import { createShellContext, inspectorsOf, useProducts } from "./contributions";
import { Icon } from "./Icon";
import { AgentRing, YouDot } from "./Marks";
import { ModelSheet } from "./ModelSheet";
import type { ScreenProps } from "./navigation";
import { TranscriptItemView } from "./Transcript";
import { Menu, T, ToastView, type MenuItem } from "./ui";
import { useNow } from "./useNow";

type SheetState = { kind: "model" } | { kind: "aside" } | { kind: "inspector"; id: string; focus: string | null } | { kind: "menu"; title?: string; items: MenuItem[] } | null;

export function ThreadScreen({
  route,
  navigation,
}: {
  route: { params: { id: string } };
  navigation: Pick<ScreenProps<"Thread">["navigation"], "goBack">;
}) {
  const { id } = route.params;
  const { c } = useTheme();
  const store = useStore();
  const state = useAppState();
  const products = useProducts();
  const insets = useSafeAreaInsets();
  const [sheet, setSheet] = useState<SheetState>(null);
  const scroll = useRef<ScrollViewInstance>(null);
  const atBottom = useRef(true);

  const thread = useMemo(() => store.threads().find((t) => t.id === id) ?? null, [store, state.snapshot, state.optimistic, id]);
  const followed = state.snapshot.followed === id;
  const session = followed ? state.snapshot.session : null;
  const running = !!session?.running;
  const now = useNow(running ? 1000 : 60_000);
  const ctx = createShellContext(store, state, thread);

  useEffect(() => {
    if (state.snapshot.followed !== id) void store.openThread(id);
  }, [id]); // eslint-disable-line react-hooks/exhaustive-deps

  useEffect(() => {
    products.forEach((p) => p.onOpenThread?.(ctx));
  }, [id, thread?.cwd]); // eslint-disable-line react-hooks/exhaustive-deps

  // A handoff draft goes back to the list, which opens it as a new thread.
  useEffect(() => {
    if (state.handoff?.sourceSession === id) navigation.goBack();
  }, [state.handoff, id, navigation]);

  const { items } = useMemo(
    () => (session ? foldTranscript({ session, durations: new Map(Object.entries(state.durations)) }) : { items: [] }),
    [session, state.durations],
  );
  const pending = state.pending.filter((p) => p.session === id && p.op === "prompt");

  const asks = session?.asks ?? [];
  const ask = asks.find((a) => a.askId === session?.answering) ?? asks.find((a) => a.request.type === "secret") ?? null;
  const attention = ask ? "needs" : running ? "working" : thread ? attentionOf(thread) : "idle";
  const workingMs = running && state.turnStartedAt !== null ? now - state.turnStartedAt : null;

  const catalog = useMemo(() => modelCatalog(state.snapshot.providers), [state.snapshot.providers]);
  const modelRef = session?.model ?? thread?.model ?? null;
  const model = findModel(catalog, modelRef);
  const effort = state.efforts[id] ?? model?.defaultEffort ?? null;
  const connected = state.snapshot.line === "connected";
  const commandCwd = thread?.cwd ?? null;
  const commandProvider = model?.provider ?? null;

  useEffect(() => {
    if (!connected || running) return;
    void store.loadCommands(commandCwd, commandProvider);
  }, [store, id, connected, commandCwd, commandProvider, running]);
  const usage = session?.usage;
  const contextPercent = usage?.contextTokens && usage.contextWindow ? Math.round((usage.contextTokens / usage.contextWindow) * 100) : null;

  const pills = inspectorsOf(products)
    .map((i) => ({ id: i.id, text: i.pill(ctx) }))
    .filter((p): p is { id: string; text: string } => !!p.text);
  const inspector = sheet?.kind === "inspector" ? inspectorsOf(products).find((i) => i.id === sheet.id) : undefined;

  const threadMenu: MenuItem[] = [
    { title: "Aside", detail: "Ask a side question. The thread does not change.", onPress: () => setSheet({ kind: "aside" }) },
    { title: "Hand off to a new thread", detail: "Draft the first prompt of a fresh thread.", onPress: () => void store.handoff(id, null) },
    { title: "Compact", detail: "Summarize the context to free space.", onPress: () => void store.compact(id) },
    thread?.inbox.pinned ? { title: "Unpin", onPress: () => void store.organize(id, { type: "unpin" }, "Thread unpinned") } : { title: "Pin", onPress: () => void store.organize(id, { type: "pin" }, "Thread pinned") },
    { title: "Snooze until tomorrow", detail: "Tomorrow, 9:00", onPress: () => void store.organize(id, { type: "snooze", until: tomorrowAtNine(new Date()) }, "Thread snoozed") },
    { title: "Settle", onPress: () => void store.organize(id, { type: "settle" }, "Thread settled") },
  ];

  const Strip = products.find((p) => p.ContextStrip)?.ContextStrip;

  return (
    <View style={{ flex: 1, backgroundColor: c.shell }}>
      <View style={{ paddingTop: insets.top, flexDirection: "row", alignItems: "center", paddingHorizontal: 4, minHeight: 52 + insets.top }}>
        <Pressable accessibilityRole="button" accessibilityLabel="Back" onPress={() => navigation.goBack()} style={{ width: TOUCH, height: TOUCH, alignItems: "center", justifyContent: "center" }}>
          <Icon name="back" size={18} />
        </Pressable>
        <View style={{ flex: 1, paddingHorizontal: 4 }}>
          <T variant="ui" numberOfLines={1} style={{ fontSize: 15, fontFamily: "HankenGrotesk_600SemiBold" }} accessibilityRole="header">
            {thread?.title ?? "Thread"}
          </T>
          {attention === "needs" ? (
            <View style={{ flexDirection: "row", alignItems: "center", gap: 6 }}>
              <YouDot size={7} />
              <T variant="meta" tone="youInk">
                Your move
              </T>
            </View>
          ) : attention === "working" ? (
            <View style={{ flexDirection: "row", alignItems: "center", gap: 6 }}>
              <AgentRing />
              <T variant="meta" tone="agent">
                {workingMs !== null ? `Working ${formatDuration(workingMs)}` : "Working"}
              </T>
            </View>
          ) : null}
        </View>
        {pills.map((p) => (
          <Pressable
            key={p.id}
            accessibilityRole="button"
            onPress={() => setSheet({ kind: "inspector", id: p.id, focus: null })}
            style={{ minHeight: TOUCH, justifyContent: "center", paddingHorizontal: 4 }}
          >
            {({ pressed }) => (
              <View style={{ paddingHorizontal: 10, paddingVertical: 6, borderRadius: radius.button, backgroundColor: pressed ? c.selectedF : c.hoverF }}>
                <T variant="meta">{p.text}</T>
              </View>
            )}
          </Pressable>
        ))}
        <Pressable accessibilityRole="button" accessibilityLabel="Thread actions" onPress={() => setSheet({ kind: "menu", title: thread?.title, items: threadMenu })} style={{ width: TOUCH, height: TOUCH, alignItems: "center", justifyContent: "center" }}>
          <Icon name="more" />
        </Pressable>
      </View>

      <KeyboardAvoidingView style={{ flex: 1 }} behavior={Platform.OS === "ios" ? "padding" : undefined}>
        <View style={{ flex: 1, backgroundColor: c.stage, borderTopLeftRadius: radius.stage, borderTopRightRadius: radius.stage, overflow: "hidden" }}>
          <ScrollView
            ref={scroll}
            keyboardDismissMode="interactive"
            keyboardShouldPersistTaps="handled"
            contentContainerStyle={{ padding: 16, gap: 14, paddingBottom: 24 }}
            onScroll={(e) => {
              const { contentOffset, contentSize, layoutMeasurement } = e.nativeEvent;
              atBottom.current = contentOffset.y + layoutMeasurement.height >= contentSize.height - 48;
            }}
            scrollEventThrottle={64}
            onContentSizeChange={() => {
              if (atBottom.current) scroll.current?.scrollToEnd({ animated: false });
            }}
          >
            {session === null ? (
              <T variant="ui" tone="ink3">
                {state.snapshot.followLine ?? "Loading the thread."}
              </T>
            ) : null}
            {items.map((item) => (
              <TranscriptItemView
                key={item.id}
                item={item}
                ctx={ctx}
                workingMs={workingMs}
                actions={{
                  openInspector: (inspectorId, focus) => setSheet({ kind: "inspector", id: inspectorId, focus }),
                  openMenu: (title, menu) => menu && setSheet({ kind: "menu", title, items: menu.items }),
                }}
              />
            ))}
            {pending.map((p) => (
              <View key={p.send} style={{ alignSelf: "flex-end", maxWidth: "86%", backgroundColor: c.block, borderRadius: radius.block, paddingHorizontal: 14, paddingVertical: 10, opacity: 0.6 }} accessibilityLabel="Sending">
                <T variant="body">{p.text}</T>
              </View>
            ))}
            {session?.outcome?.type === "error" ? (
              <T variant="meta" tone="delInk">
                {session.outcome.text}
              </T>
            ) : null}
          </ScrollView>

          {ask ? <AskCard key={ask.askId} ask={ask} onAnswer={(answer) => store.answer(id, ask.askId, answer)} /> : null}
          <View style={{ paddingBottom: insets.bottom + 4 }}>
            <Composer
              session={id}
              draft={state.drafts[id] ?? ""}
              running={running}
              askOpen={!!ask}
              modelName={model?.name ?? modelRef}
              modelRef={model?.ref ?? modelRef}
              effort={effort}
              hasEfforts={(model?.efforts.length ?? 0) > 0}
              contextPercent={contextPercent}
              onOpenModel={() => setSheet({ kind: "model" })}
              commands={state.commands}
            />
            {Strip && !ask ? <Strip ctx={ctx} /> : <View style={{ height: 8 }} />}
          </View>
        </View>
      </KeyboardAvoidingView>

      <ToastView toast={state.toast} bottom={insets.bottom + 140} onUndo={() => store.undo()} onAction={(t) => store.runToastAction(t.id)} onDismiss={() => store.dismissToast()} />
      <ModelSheet
        visible={sheet?.kind === "model"}
        onClose={() => setSheet(null)}
        current={model?.ref ?? modelRef}
        effort={effort}
        onSelect={(ref, nextEffort) => void store.setModel(id, ref, nextEffort)}
      />
      <AsideSheet visible={sheet?.kind === "aside"} onClose={() => setSheet(null)} session={id} />
      {inspector ? <inspector.Sheet ctx={ctx} visible onClose={() => setSheet(null)} focus={sheet?.kind === "inspector" ? sheet.focus : null} /> : null}
      <Menu visible={sheet?.kind === "menu"} title={sheet?.kind === "menu" ? sheet.title : undefined} items={sheet?.kind === "menu" ? sheet.items : []} onClose={() => setSheet(null)} />
    </View>
  );
}
