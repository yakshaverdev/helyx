// The Changes sheet of Helyx Code: the Inspector pane of the desktop, as a
// sheet in `shell`. The scope is `This turn`, `Uncommitted`, or `Branch`. Each
// file is a card with its counts, and a tap opens its hunks. The foot has the
// commit message, `Commit`, and `Push`, in reach of the thumb.

import { useEffect, useMemo, useState } from "react";
import { Pressable, View } from "react-native";
import { cutPath, formatCounts, formatSummary, parseUnifiedDiff, statusLetter, totalsOfFiles } from "../../../../clients/mobile/src/lib/diff";
import { haptic } from "../../../../clients/mobile/src/lib/haptics";
import type { ShellContext } from "../../../../clients/mobile/src/shell/contributions";
import { Icon } from "../../../../clients/mobile/src/shell/Icon";
import { Button, Field, Segmented, Sheet, T } from "../../../../clients/mobile/src/shell/ui";
import { useTheme } from "../../../../clients/mobile/src/theme/ThemeProvider";
import { radius, TOUCH } from "../../../../clients/mobile/src/theme/tokens";
import { BranchIcon } from "./BranchIcon";
import { codingOf, codingState } from "./codingStore";
import { rootOf, worktreeOf } from "./grouping";
import { DiffLines } from "./DiffView";

type Scope = "turn" | "uncommitted" | "branch";

export function ChangesSheet({ ctx, visible, onClose, focus }: { ctx: ShellContext; visible: boolean; onClose: () => void; focus: string | null }) {
  const { c } = useTheme();
  const { state, thread } = ctx;
  const coding = codingOf(ctx.store);
  const code = codingState(state);
  const cwd = thread?.cwd ?? "";
  const session = thread?.id ?? "";
  const [scope, setScope] = useState<Scope>(focus?.startsWith("turn") ? "turn" : "uncommitted");
  const [open, setOpen] = useState<Map<string, boolean>>(() => new Map());
  const [picked, setPicked] = useState<Map<string, boolean>>(() => new Map());
  const [message, setMessage] = useState("");
  const [busy, setBusy] = useState(false);
  const worktree = worktreeOf(cwd, code.worktrees);
  const checkpoints = code.checkpoints[session] ?? [];

  const loadChanges = () => {
    if (!cwd) return;
    if (scope === "turn") {
      const turnId = focus?.startsWith("turn:") ? focus.slice(5) : checkpoints[0]?.turnId;
      const at = checkpoints.findIndex((cp) => cp.turnId === turnId);
      const from = checkpoints[at + 1]?.turnId ?? turnId;
      if (from) void coding.requestTurnChanges(session, from, at > 0 ? turnId ?? null : null, cwd);
    } else {
      void coding.requestChanges(cwd, scope);
    }
  };

  useEffect(() => {
    if (!visible || !cwd) return;
    loadChanges();
  }, [visible, scope, cwd]); // eslint-disable-line react-hooks/exhaustive-deps

  const activeChanges = code.changes && code.changes.cwd === cwd && code.changes.scope === scope ? code.changes : null;
  const truncated = Boolean(activeChanges?.truncated);

  const files = useMemo(() => {
    if (!activeChanges) return [];
    const parsed = parseUnifiedDiff(activeChanges.diff ?? "");
    const byPath = new Map(parsed.map((f) => [f.path, f]));
    const listed = activeChanges.files ?? [];
    if (listed.length === 0) return parsed.map((f) => ({ ...f, status: "modified" as const }));
    return listed.map((g) => ({
      ...(byPath.get(g.path) ?? { path: g.path, hunks: [], added: g.added ?? 0, removed: g.removed ?? 0 }),
      status: g.status,
    }));
  }, [activeChanges]);
  const isSelected = (f: { path: string; status: string; hunks: unknown[] }) =>
    picked.get(f.path) ?? (!truncated && f.status !== "untracked" && f.hunks.length > 0);
  const chosen = scope === "uncommitted" && activeChanges ? files.filter(isSelected) : [];
  const totals = totalsOfFiles(files);
  const ahead = worktree?.ahead ?? 0;
  const pushable = Boolean(cwd) && (ahead > 0 || code.lastCommit !== null);

  const commit = async () => {
    if (!cwd || !chosen.length || !activeChanges) return;
    setBusy(true);
    const ok = await coding.commit(
      cwd,
      message.trim(),
      chosen.map((f) => f.path),
    );
    setBusy(false);
    if (!ok) return;
    haptic.success();
    setMessage("");
    setPicked(new Map());
    void coding.requestChanges(cwd, "uncommitted");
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
        {!activeChanges ? (
          code.changesError ? (
            <View style={{ paddingVertical: 16, gap: 10, alignItems: "flex-start" }}>
              <T variant="ui" tone="delInk">
                {code.changesError}
              </T>
              <Button label="Retry" kind="quiet" onPress={loadChanges} />
            </View>
          ) : (
            <T variant="ui" tone="ink3" style={{ paddingVertical: 16 }}>
              Reading changes…
            </T>
          )
        ) : files.length === 0 ? (
          <T variant="ui" tone="ink3" style={{ paddingVertical: 16 }}>
            {scope === "uncommitted" ? "Nothing to commit. The worktree is clean." : "No changes in this scope."}
          </T>
        ) : null}
        {files.map((f) => {
          const checked = isSelected(f);
          const expanded = open.get(f.path) ?? false;
          return (
            <View key={f.path} style={{ backgroundColor: c.stage, borderRadius: radius.card, overflow: "hidden" }}>
              <View style={{ minHeight: TOUCH, flexDirection: "row", alignItems: "center", gap: 6, paddingHorizontal: 10 }}>
                {scope === "uncommitted" ? (
                  <Pressable
                    accessibilityRole="checkbox"
                    accessibilityState={{ checked }}
                    accessibilityLabel={`Include ${f.path} in commit`}
                    hitSlop={8}
                    onPress={() =>
                      setPicked((p) => {
                        const next = new Map(p);
                        next.set(f.path, !checked);
                        return next;
                      })
                    }
                    style={{ width: 22, height: 22, borderRadius: 4, borderWidth: 1, borderColor: checked ? c.ink : c.line, backgroundColor: checked ? c.ink : "transparent", alignItems: "center", justifyContent: "center" }}
                  >
                    {checked ? <T variant="meta" style={{ color: c.stage }}>✓</T> : null}
                  </Pressable>
                ) : null}
                <Pressable
                  accessibilityRole="button"
                  accessibilityState={{ expanded }}
                  onPress={() =>
                    setOpen((o) => {
                      const next = new Map(o);
                      next.set(f.path, !expanded);
                      return next;
                    })
                  }
                  style={{ flex: 1, minHeight: TOUCH, flexDirection: "row", alignItems: "center", gap: 8 }}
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
                  <Icon name={expanded ? "chevronDown" : "chevronRight"} size={12} color={c.ink3} />
                </Pressable>
              </View>
              {expanded
                ? f.hunks.length > 0
                  ? f.hunks.map((h, i) => (
                      <View key={i} style={{ paddingBottom: 6 }}>
                        <T variant="mono" tone="ink3" style={{ paddingHorizontal: 10 }} numberOfLines={1}>
                          {h.header}
                        </T>
                        <DiffLines lines={h.lines} />
                      </View>
                    ))
                  : (
                      <T variant="meta" tone="ink3" style={{ paddingHorizontal: 10, paddingBottom: 10 }}>
                        {f.status === "untracked"
                          ? "Untracked file. Check the box to include it in the commit."
                          : "Diff not shown (binary or truncated). Check the box to include it in the commit."}
                      </T>
                    )
                : null}
            </View>
          );
        })}
        {truncated ? (
          <T variant="meta" tone="ink3">
            The server cut this diff. All files are unselected by default.
          </T>
        ) : null}
      </View>

      <View style={{ paddingHorizontal: 16, paddingTop: 20, gap: 8 }}>
        <Field value={message} onChangeText={setMessage} placeholder="Commit message" multiline accessibilityLabel="Commit message" />
        <View style={{ flexDirection: "row", gap: 8 }}>
          <Button label={busy ? "Committing…" : "Commit"} kind="ink" style={{ flex: 1 }} disabled={busy || !activeChanges || !message.trim() || chosen.length === 0 || scope !== "uncommitted"} onPress={() => void commit()} />
          <Button
            label={pushable ? `Push ${Math.max(ahead, 1)} ${Math.max(ahead, 1) === 1 ? "commit" : "commits"}` : "Push"}
            kind={pushable ? "ink" : "quiet"}
            style={{ flex: 1 }}
            disabled={!pushable}
            onPress={() => {
              if (!cwd) return;
              void coding.pushCommits(cwd).then(() => haptic.success());
            }}
          />
        </View>
      </View>
    </Sheet>
  );
}
