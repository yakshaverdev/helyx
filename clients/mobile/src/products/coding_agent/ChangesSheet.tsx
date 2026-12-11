// The Changes sheet of Helyx Code: the Inspector pane of the desktop, as a
// sheet in `shell`. The scope is `This turn`, `Uncommitted`, or `Branch`. Each
// file is a card with its counts, and a tap opens its hunks. The foot has the
// commit message, `Commit`, and `Push`, in reach of the thumb.

import { useEffect, useMemo, useState } from "react";
import { Pressable, View } from "react-native";
import { cutPath, formatCounts, formatSummary, parseUnifiedDiff, statusLetter, totalsOfFiles } from "../../lib/diff";
import { haptic } from "../../lib/haptics";
import type { ShellContext } from "../../shell/contributions";
import { Icon } from "../../shell/Icon";
import { Button, Field, Segmented, Sheet, T } from "../../shell/ui";
import { useTheme } from "../../theme/ThemeProvider";
import { radius, TOUCH } from "../../theme/tokens";
import { BranchIcon } from "./BranchIcon";
import { rootOf, worktreeOf } from "./grouping";
import { DiffLines } from "./DiffView";

type Scope = "turn" | "uncommitted" | "branch";

export function ChangesSheet({ ctx, visible, onClose, focus }: { ctx: ShellContext; visible: boolean; onClose: () => void; focus: string | null }) {
  const { c } = useTheme();
  const { store, state, thread } = ctx;
  const cwd = thread?.cwd ?? "";
  const session = thread?.id ?? "";
  const [scope, setScope] = useState<Scope>(focus?.startsWith("turn") ? "turn" : "uncommitted");
  const [open, setOpen] = useState<{ [path: string]: boolean }>({});
  const [message, setMessage] = useState("");
  const [busy, setBusy] = useState(false);
  const worktree = worktreeOf(cwd, state.snapshot.worktrees);
  const checkpoints = state.checkpoints[session] ?? [];

  useEffect(() => {
    if (!visible || !cwd) return;
    if (scope === "turn") {
      const turnId = focus?.startsWith("turn:") ? focus.slice(5) : checkpoints[0]?.turnId;
      const at = checkpoints.findIndex((cp) => cp.turnId === turnId);
      const from = checkpoints[at + 1]?.turnId ?? turnId;
      if (from) void store.requestTurnChanges(session, from, at > 0 ? turnId ?? null : null);
    } else {
      void store.requestChanges(cwd, scope);
    }
  }, [visible, scope, cwd]); // eslint-disable-line react-hooks/exhaustive-deps

  const files = useMemo(() => {
    const parsed = parseUnifiedDiff(state.changes?.diff ?? "");
    return parsed.map((f) => ({ ...f, status: state.changes?.files.find((g) => g.path === f.path)?.status ?? "modified" }));
  }, [state.changes]);
  const totals = totalsOfFiles(files);
  const ahead = worktree?.ahead ?? 0;
  const pushable = ahead > 0 || state.lastCommit !== null;

  const commit = async () => {
    setBusy(true);
    await store.commit(cwd, message.trim());
    haptic.success();
    setMessage("");
    setBusy(false);
    void store.requestChanges(cwd, "uncommitted");
  };

  return (
    <Sheet
      visible={visible}
      onClose={onClose}
      ground="shell"
      title={
        <View>
          <T variant="title" accessibilityRole="header">
            Changes
          </T>
          <T variant="meta" tone="ink3">
            {formatSummary(totals)}
          </T>
        </View>
      }
    >
      <View style={{ flexDirection: "row", alignItems: "center", gap: 6, paddingHorizontal: 16, paddingBottom: 10 }}>
        <BranchIcon />
        {worktree && worktree.path !== rootOf(cwd) ? (
          <>
            <T variant="label" tone="ink2">
              Worktree
            </T>
            <T variant="mono" numberOfLines={1} style={{ flexShrink: 1 }}>
              {worktree.branch ?? worktree.head ?? "detached"}
            </T>
          </>
        ) : (
          <T variant="label" tone="ink2">
            {worktree?.branch ? `Main checkout · ${worktree.branch}` : "Main checkout"}
          </T>
        )}
      </View>
      <View style={{ paddingHorizontal: 16, paddingBottom: 12 }}>
        <Segmented<Scope>
          value={scope}
          onChange={setScope}
          options={[
            { value: "turn", label: "This turn" },
            { value: "uncommitted", label: "Uncommitted" },
            { value: "branch", label: "Branch" },
          ]}
        />
      </View>

      <View style={{ paddingHorizontal: 16, gap: 8 }}>
        {files.length === 0 ? (
          <T variant="ui" tone="ink3" style={{ paddingVertical: 16 }}>
            {scope === "uncommitted" ? "Nothing to commit. The worktree is clean." : "No changes in this scope."}
          </T>
        ) : null}
        {files.map((f) => (
          <View key={f.path} style={{ backgroundColor: c.stage, borderRadius: radius.card, overflow: "hidden" }}>
            <Pressable
              accessibilityRole="button"
              accessibilityState={{ expanded: !!open[f.path] }}
              onPress={() => setOpen((o) => ({ ...o, [f.path]: !o[f.path] }))}
              style={{ minHeight: TOUCH, flexDirection: "row", alignItems: "center", gap: 8, paddingHorizontal: 10 }}
            >
              <T variant="mono" tone="ink3" style={{ width: 12 }}>
                {statusLetter(f.status)}
              </T>
              <T variant="mono" numberOfLines={1} style={{ flex: 1 }}>
                {cutPath(f.path)}
              </T>
              <T variant="meta" tone="ink3">
                {formatCounts(f.added, f.removed)}
              </T>
              <Icon name={open[f.path] ? "chevronDown" : "chevronRight"} size={12} color={c.ink3} />
            </Pressable>
            {open[f.path]
              ? f.hunks.map((h, i) => (
                  <View key={i} style={{ paddingBottom: 6 }}>
                    <T variant="mono" tone="ink3" style={{ paddingHorizontal: 10 }} numberOfLines={1}>
                      {h.header}
                    </T>
                    <DiffLines lines={h.lines} />
                  </View>
                ))
              : null}
          </View>
        ))}
        {state.changes?.truncated ? (
          <T variant="meta" tone="ink3">
            The server cut this diff.
          </T>
        ) : null}
      </View>

      <View style={{ paddingHorizontal: 16, paddingTop: 20, gap: 8 }}>
        <Field value={message} onChangeText={setMessage} placeholder="Commit message" multiline accessibilityLabel="Commit message" />
        <View style={{ flexDirection: "row", gap: 8 }}>
          <Button label={busy ? "Committing…" : "Commit"} kind="ink" style={{ flex: 1 }} disabled={busy || !message.trim() || files.length === 0 || scope !== "uncommitted"} onPress={() => void commit()} />
          <Button
            label={pushable ? `Push ${Math.max(ahead, 1)} ${Math.max(ahead, 1) === 1 ? "commit" : "commits"}` : "Push"}
            kind={pushable ? "ink" : "quiet"}
            style={{ flex: 1 }}
            disabled={!pushable}
            onPress={() => {
              void store.pushCommits(cwd).then(() => haptic.success());
            }}
          />
        </View>
      </View>
    </Sheet>
  );
}
