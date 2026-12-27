// The preferences of the person: the stored values over the defaults of the
// settings rows, the look that they give to the document, and the system
// notices that they turn on.

import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { version } from "../../package.json";
import { codeFontStack, codeSize } from "../lib/appearance";
import type { BootParams } from "../lib/boot";
import type { Bridge } from "../lib/bridge";
import type { ModelEntry } from "../lib/models";
import { askToNotify, canNotify, noticesOf, notify } from "../lib/notify";
import { loadPrefs, readPref, resolveTheme, savePrefs, type Prefs, type ThemePref } from "../lib/prefs";
import type { DesktopState } from "../lib/types";
import { prefDefaults, type Registry } from "./regions";
import { shellSettings } from "./settingsPages";
import { copyText } from "./ui";
import { useMedia } from "./useMedia";

interface Input {
  boot: BootParams;
  bridge: Bridge;
  state: DesktopState;
  catalog: ModelEntry[];
  registry: Registry;
  /** True when the active workspace supports thread-based scheduled task drafting. */
  isThreads?: boolean;
  /** The open thread: it needs no notice while the person looks at it. */
  selected: string | null;
  toast: (message: string) => void;
  fail: (e: unknown) => void;
}

export function usePrefs({ boot, bridge, state, catalog, registry, isThreads = true, selected, toast, fail }: Input) {
  const [prefs, setPrefs] = useState<Prefs>(() => ({
    ...loadPrefs(),
    ...(boot.theme ? { "appearance.theme": boot.theme } : {}),
    ...(boot.accent ? { "appearance.accent": boot.accent } : {}),
  }));
  const systemDark = useMedia("(prefers-color-scheme: dark)");

  const settingsGroups = useMemo(
    () =>
      shellSettings({
        state,
        catalog,
        products: registry.settings,
        commands: registry.commands,
        preview: bridge.preview,
        notifications: canNotify(),
        version,
        canDraftSchedule: isThreads,
        copy: (text, done) => copyText(text).then(() => toast(done), fail),
        reveal: (path) => bridge.openInFinder(path).catch(fail),
      }),
    [state, catalog, registry, isThreads, bridge, toast, fail],
  );
  const defaults = useMemo(() => prefDefaults(settingsGroups as Parameters<typeof prefDefaults>[0]), [settingsGroups]);
  const pref = useCallback(<T,>(key: string) => readPref<T>(prefs, defaults, key), [prefs, defaults]);
  const setPref = useCallback((key: string, value: unknown) => {
    setPrefs((p) => {
      const next = { ...p, [key]: value };
      savePrefs(next);
      return next;
    });
  }, []);

  // --- The look of the document ---

  const theme = resolveTheme(pref<ThemePref>("appearance.theme"), systemDark);
  const accent = pref<string>("appearance.accent");
  const textSize = pref<string>("appearance.textSize");
  const motion = pref<boolean>("appearance.motion");
  const codeFont = codeFontStack(pref<string>("appearance.codeFont"));
  const codePx = codeSize(pref<number>("appearance.codeSize"));
  useEffect(() => {
    const root = document.documentElement;
    root.dataset.theme = theme;
    root.dataset.accent = accent;
    root.dataset.text = textSize;
    root.dataset.motion = motion ? "on" : "off";
    root.style.setProperty("--mono", codeFont);
    root.style.setProperty("--code-size", `${codePx}px`);
  }, [theme, accent, textSize, motion, codeFont, codePx]);

  // --- Notifications ---

  const noticeAsks = pref<boolean>("notifications.asks");
  const noticeDone = pref<boolean>("notifications.done");
  useEffect(() => {
    if (noticeAsks || noticeDone) askToNotify();
  }, [noticeAsks, noticeDone]);
  const seen = useRef(state.threads);
  useEffect(() => {
    const before = seen.current;
    seen.current = state.threads;
    // A thread that the person looks at needs no notice.
    const away = typeof document !== "undefined" && document.hidden;
    for (const n of noticesOf(before, state.threads)) {
      if (n.session === selected && !away) continue;
      if (n.kind === "asks" && noticeAsks) notify(n.title, "Needs you");
      if (n.kind === "done" && noticeDone) notify(n.title, "The turn ended");
    }
  }, [state.threads]);

  return { pref, setPref, settingsGroups };
}
