// The New thread sheet: the prompt has focus. Under it, the folder and the
// fields of the product. The foot has the model and the effort as text, and
// one `ink` button, `Start thread`. The app pushes the new thread at once.

import { useEffect, useMemo, useState } from "react";
import { Pressable, ScrollView, View } from "react-native";
import { basename } from "../lib/attention";
import { effortFor, findModel, modelCatalog, splitRef } from "../lib/models";
import { useAppState, useStore } from "../lib/store";
import type { StartRequest } from "../lib/types";
import { useTheme } from "../theme/ThemeProvider";
import { TOUCH } from "../theme/tokens";
import { createShellContext, groupingOf, useProducts } from "./contributions";
import { ModelSheet } from "./ModelSheet";
import { ProviderIcon } from "./ProviderIcon";
import { Button, Chip, Field, SectionLabel, Sheet, T } from "./ui";

export function NewThreadSheet({ visible, cwd: preset, onClose, onStarted }: { visible: boolean; cwd: string | null; onClose: () => void; onStarted: (id: string) => void }) {
  const { c } = useTheme();
  const store = useStore();
  const state = useAppState();
  const products = useProducts();
  const start = products.find((p) => p.start)?.start;
  const threads = useMemo(() => store.threads(), [store, state.snapshot]);
  // The folders of the groups of the product (their roots), else the folders of the threads.
  const folders = useMemo(() => {
    const grouping = groupingOf(products);
    const roots = grouping ? grouping(threads).map((g) => g.cwd) : threads.map((t) => t.cwd);
    return [...new Set(roots)].filter((f): f is string => !!f);
  }, [threads, products]);
  const catalog = useMemo(() => modelCatalog(state.snapshot.providers), [state.snapshot.providers]);

  const [prompt, setPrompt] = useState("");
  const [cwd, setCwd] = useState("");
  const [values, setValues] = useState<{ [key: string]: string }>({});
  const [model, setModel] = useState<string | null>(null);
  const [effort, setEffort] = useState<string | null>(null);
  const [picking, setPicking] = useState(false);
  const [busy, setBusy] = useState(false);
  const ctx = createShellContext(store, state, null);

  useEffect(() => {
    if (!visible) return;
    const folder = preset ?? folders[0] ?? "";
    setCwd(folder);
    setPrompt(state.handoff?.prompt ?? "");
    setValues(start ? start.initial(ctx, folder) : {});
    const first = findModel(catalog, state.modelMemory.recent[0]) ?? catalog[0];
    setModel(first?.ref ?? null);
    setEffort(effortFor(first, null));
    setBusy(false);
  }, [visible]); // eslint-disable-line react-hooks/exhaustive-deps

  const entry = findModel(catalog, model);

  const submit = async () => {
    setBusy(true);
    const startGen = store.getState().serverGen;
    const base: StartRequest = { cwd: cwd.trim() || null, prompt, model, effort };
    const request = start ? start.apply(values, base) : base;
    const previous = state.snapshot.followed;
    const send = await store.startThread(request);
    if (send === null || store.getState().serverGen !== startGen) {
      setBusy(false);
      return;
    }
    const id = await store.waitForFollow(previous);
    if (store.getState().serverGen !== startGen) {
      setBusy(false);
      return;
    }
    store.clearHandoff();
    if (!id) {
      setBusy(false);
      return;
    }
    await store.afterStart(id, request);
    if (store.getState().serverGen !== startGen) {
      setBusy(false);
      return;
    }
    onStarted(id);
  };

  return (
    <Sheet visible={visible} onClose={onClose} title="New thread" ground="stage">
      <View style={{ paddingHorizontal: 16 }}>
        <Field autoFocus multiline value={prompt} onChangeText={setPrompt} placeholder="Tell Helyx what to do" style={{ minHeight: 120, textAlignVertical: "top" }} accessibilityLabel="First prompt" />
      </View>
      <SectionLabel>Folder</SectionLabel>
      <ScrollView horizontal showsHorizontalScrollIndicator={false} contentContainerStyle={{ paddingHorizontal: 12, gap: 4 }}>
        {folders.map((f) => (
          <Pressable key={f} accessibilityRole="radio" accessibilityState={{ selected: f === cwd }} onPress={() => {
            setCwd(f);
            if (start) setValues(start.initial(ctx, f));
          }} style={{ minHeight: TOUCH, justifyContent: "center", paddingHorizontal: 12, borderRadius: 8, backgroundColor: f === cwd ? c.selectedF : "transparent" }}>
            <T variant="label">{basename(f)}</T>
          </Pressable>
        ))}
      </ScrollView>
      <View style={{ paddingHorizontal: 16, paddingTop: 4 }}>
        <Field mono value={cwd} onChangeText={setCwd} placeholder="/path/to/folder (optional)" autoCapitalize="none" autoCorrect={false} accessibilityLabel="Folder path" />
      </View>
      {start ? <start.Fields ctx={ctx} cwd={cwd} values={values} onChange={setValues} /> : null}
      <View style={{ flexDirection: "row", alignItems: "center", paddingHorizontal: 10, paddingTop: 16, gap: 4 }}>
        <Chip label={entry?.name ?? "Model"} leading={entry ? <ProviderIcon id={splitRef(entry.ref).provider} /> : null} onPress={() => setPicking(true)} />
        {entry?.efforts.length ? <Chip label={effort ?? "Effort"} onPress={() => setPicking(true)} /> : null}
        <View style={{ flex: 1 }} />
        <Button label={busy ? "Starting…" : "Start thread"} kind="ink" disabled={busy} onPress={() => void submit()} />
      </View>
      <ModelSheet
        visible={picking}
        onClose={() => setPicking(false)}
        current={model}
        effort={effort}
        onSelect={(ref, e) => {
          setModel(ref);
          setEffort(e);
        }}
      />
    </Sheet>
  );
}
