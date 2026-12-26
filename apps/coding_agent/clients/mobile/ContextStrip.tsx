// The context strip of Helyx Code: one quiet row under the composer with the
// project, the worktree, and the permission trigger. At the default mode the
// trigger is `ink-3`; an elevated mode is `you-ink` with a filled shield.

import { useState } from "react";
import { Pressable, View } from "react-native";
import { basename } from "../../../../clients/mobile/src/lib/attention";
import { splitRef } from "../../../../clients/mobile/src/lib/models";
import type { ShellContext } from "../../../../clients/mobile/src/shell/contributions";
import { Icon } from "../../../../clients/mobile/src/shell/Icon";
import { Menu, T } from "../../../../clients/mobile/src/shell/ui";
import { useTheme } from "../../../../clients/mobile/src/theme/ThemeProvider";
import { TOUCH } from "../../../../clients/mobile/src/theme/tokens";
import { codingOf, codingState } from "./codingStore";
import { projectOf, workspaceFacet } from "./grouping";
import { MODES, modeLabel, modeOf, rememberMode, usePrefsVersion } from "./prefs";

export function ContextStrip({ ctx }: { ctx: ShellContext }) {
  const { c } = useTheme();
  usePrefsVersion();
  const [menu, setMenu] = useState(false);
  const { thread, state, store } = ctx;
  if (!thread) return null;
  const facet = workspaceFacet(thread, codingState(state).worktrees);
  const provider = state.snapshot.providers.find((p) => p.id === splitRef(state.snapshot.session?.model ?? thread.model).provider);
  const mode = modeOf(thread.id);
  const elevated = mode ? MODES.find((m) => m.id === mode)?.elevated ?? false : false;
  const parts = thread.cwd
    ? [projectOf(thread), facet ?? basename(thread.cwd), facet ? "worktree" : "main checkout"]
    : [projectOf(thread)];
  return (
    <View style={{ flexDirection: "row", alignItems: "center", paddingHorizontal: 18, minHeight: 32 }}>
      <T variant="meta" tone="ink3" numberOfLines={1} style={{ flex: 1 }}>
        {[...new Set(parts)].join(" · ")}
      </T>
      {provider?.harness ? (
        <Pressable accessibilityRole="button" accessibilityLabel={`Permission mode: ${mode ? modeLabel(mode) : "server default"}`} onPress={() => setMenu(true)} style={{ minHeight: TOUCH, flexDirection: "row", alignItems: "center", gap: 4, marginVertical: -6 }}>
          <Icon name="shield" size={13} color={elevated ? c.youInk : c.ink3} filled={elevated} />
          <T variant="meta" tone={elevated ? "youInk" : "ink3"}>
            {mode ? modeLabel(mode) : "Mode"}
          </T>
        </Pressable>
      ) : null}
      <Menu
        visible={menu}
        onClose={() => setMenu(false)}
        title="Permission mode"
        items={MODES.map((m) => ({
          title: m.id === mode ? `${m.label} (current)` : m.label,
          detail: m.detail,
          onPress: () => {
            rememberMode(thread.id, m.id);
            void codingOf(store).setPermission(thread.id, m.id);
          },
        }))}
      />
    </View>
  );
}
