// The fields that Helyx Code adds to the New thread sheet: the `New worktree`
// switch with its branch and base, and the permission mode. The mode defaults
// to the preference (Supervised at first), never silently to Full access.

import { Switch, View } from "react-native";
import type { ShellContext, StartContribution } from "../../shell/contributions";
import { Field, SectionLabel, Segmented, T } from "../../shell/ui";
import { useTheme } from "../../theme/ThemeProvider";
import type { PermissionMode, StartRequest } from "../../lib/types";
import { getPrefs, MODES } from "./prefs";

type Values = { [key: string]: string };

function slug(text: string): string {
  return (
    text
      .toLowerCase()
      .replace(/[^a-z0-9]+/g, "-")
      .replace(/^-+|-+$/g, "")
      .slice(0, 32) || "thread"
  );
}

function Fields({ values, onChange }: { ctx: ShellContext; cwd: string; values: Values; onChange: (v: Values) => void }) {
  const { c } = useTheme();
  const on = values.worktree === "on";
  const mode = MODES.find((m) => m.id === values.permission) ?? MODES[0];
  return (
    <View>
      <View style={{ flexDirection: "row", alignItems: "center", paddingHorizontal: 16, paddingTop: 12, minHeight: 44 }}>
        <View style={{ flex: 1 }}>
          <T variant="ui">New worktree</T>
          <T variant="meta" tone="ink3">
            The thread runs on its own branch, apart from the main checkout.
          </T>
        </View>
        <Switch value={on} onValueChange={(v) => onChange({ ...values, worktree: v ? "on" : "off" })} trackColor={{ true: c.ink, false: c.hover }} thumbColor={c.float} accessibilityLabel="New worktree" />
      </View>
      {on ? (
        <View style={{ paddingHorizontal: 16, paddingTop: 8, gap: 8 }}>
          <Field mono value={values.branch ?? ""} onChangeText={(t) => onChange({ ...values, branch: t })} placeholder="Branch name" autoCapitalize="none" autoCorrect={false} accessibilityLabel="Branch name" />
          <Field mono value={values.base ?? ""} onChangeText={(t) => onChange({ ...values, base: t })} placeholder="Base branch (HEAD when empty)" autoCapitalize="none" autoCorrect={false} accessibilityLabel="Base branch" />
        </View>
      ) : null}
      <SectionLabel>Permission mode</SectionLabel>
      <View style={{ paddingHorizontal: 16, gap: 6 }}>
        <Segmented<PermissionMode> value={mode.id} onChange={(p) => onChange({ ...values, permission: p })} options={MODES.map((m) => ({ value: m.id, label: m.label.split(" ")[0] }))} />
        <T variant="meta" tone={mode.elevated ? "youInk" : "ink3"}>
          {`${mode.label}: ${mode.detail}`}
        </T>
      </View>
    </View>
  );
}

export const startContribution: StartContribution = {
  initial: () => {
    const prefs = getPrefs();
    return { worktree: prefs.worktree ? "on" : "off", branch: "", base: "", permission: prefs.permission };
  },
  Fields,
  apply: (values, request): StartRequest => ({
    ...request,
    worktree: values.worktree === "on" ? { branch: values.branch?.trim() || slug(request.prompt), base: values.base?.trim() || null, startFromOrigin: false } : null,
    permission: (MODES.find((m) => m.id === values.permission)?.id ?? "autoAcceptEdits") as PermissionMode,
  }),
};
