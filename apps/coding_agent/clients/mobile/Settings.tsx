// The last group of Settings: the defaults of a new thread in Helyx Code.

import { Switch, View } from "react-native";
import type { ShellContext } from "../../../../clients/mobile/src/shell/contributions";
import { Group, SettingRow } from "../../../../clients/mobile/src/shell/SettingsSheet";
import { Segmented } from "../../../../clients/mobile/src/shell/ui";
import { useTheme } from "../../../../clients/mobile/src/theme/ThemeProvider";
import type { PermissionMode } from "../../../../clients/mobile/src/lib/types";
import { getPrefs, MODES, setPrefs, usePrefsVersion } from "./prefs";

export function CodeSettings(_: { ctx: ShellContext }) {
  const { c } = useTheme();
  usePrefsVersion();
  const prefs = getPrefs();
  return (
    <Group title="Helyx Code">
      <SettingRow first title="Default permission mode" sentence={MODES.find((m) => m.id === prefs.permission)?.detail} />
      <View style={{ paddingHorizontal: 10, paddingBottom: 10 }}>
        <Segmented<PermissionMode> value={prefs.permission} onChange={(p) => setPrefs({ permission: p })} options={MODES.map((m) => ({ value: m.id, label: m.label.split(" ")[0] }))} />
      </View>
      <SettingRow
        title="New worktree by default"
        sentence="A new thread runs on its own branch."
        control={<Switch value={prefs.worktree} onValueChange={(v) => setPrefs({ worktree: v })} trackColor={{ true: c.ink, false: c.hover }} thumbColor={c.float} accessibilityLabel="New worktree by default" />}
      />
    </Group>
  );
}
