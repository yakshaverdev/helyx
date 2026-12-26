// Unified diff lines in mono, with one number column: the new number, or the
// old number on a removed line. A hunk scrolls sideways and the number column
// stays. Added and removed lines use the diff tokens.

import { ScrollView, View } from "react-native";
import { lineNumber, formatCounts } from "../../../../clients/mobile/src/lib/diff";
import type { BlockView, DiffLine } from "../../../../clients/mobile/src/lib/types";
import { T } from "../../../../clients/mobile/src/shell/ui";
import { useTheme } from "../../../../clients/mobile/src/theme/ThemeProvider";
import { radius, type as typeRoles } from "../../../../clients/mobile/src/theme/tokens";

export function DiffLines({ lines }: { lines: DiffLine[] }) {
  const { c } = useTheme();
  const width = Math.max(2, ...lines.map((l) => String(lineNumber(l) ?? "").length)) * 8 + 12;
  const tint = (l: DiffLine) => (l.kind === "added" ? c.addBg : l.kind === "removed" ? c.delBg : "transparent");
  return (
    <View style={{ flexDirection: "row" }}>
      <View style={{ width }}>
        {lines.map((l, i) => (
          <View key={i} style={{ height: typeRoles.mono.lineHeight, backgroundColor: tint(l), paddingRight: 6, alignItems: "flex-end" }}>
            <T variant="mono" tone="ink3" style={{ fontVariant: ["tabular-nums"] }}>
              {lineNumber(l) ?? ""}
            </T>
          </View>
        ))}
      </View>
      <ScrollView horizontal showsHorizontalScrollIndicator={false} style={{ flex: 1 }}>
        <View style={{ minWidth: "100%" }}>
          {lines.map((l, i) => (
            <View key={i} style={{ height: typeRoles.mono.lineHeight, backgroundColor: tint(l), paddingRight: 12 }}>
              <T variant="mono" tone={l.kind === "added" ? "addInk" : l.kind === "removed" ? "delInk" : "ink2"}>
                {`${l.kind === "added" ? "+" : l.kind === "removed" ? "−" : " "} ${l.text}`}
              </T>
            </View>
          ))}
        </View>
      </ScrollView>
    </View>
  );
}

/** The `diff` block of an edit or a write result, in the transcript. */
export function DiffBlock({ block }: { block: BlockView }) {
  const { c } = useTheme();
  if (block.type !== "diff") return null;
  const lines = block.hunks.flatMap((h) => h.lines);
  return (
    <View style={{ backgroundColor: c.block, borderRadius: radius.block, overflow: "hidden" }}>
      <View style={{ flexDirection: "row", paddingHorizontal: 10, paddingVertical: 6, gap: 8 }}>
        <T variant="mono" numberOfLines={1} style={{ flex: 1 }}>
          {block.path}
        </T>
        <T variant="meta" tone="ink3">
          {formatCounts(block.added, block.removed)}
        </T>
      </View>
      <DiffLines lines={lines} />
      {block.omittedLines > 0 ? (
        <T variant="meta" tone="ink3" style={{ padding: 8 }}>
          {`${block.omittedLines} more lines`}
        </T>
      ) : null}
      {block.cut ? (
        <T variant="meta" tone="ink3" style={{ paddingHorizontal: 8, paddingBottom: 8 }}>
          [cut]
        </T>
      ) : null}
    </View>
  );
}
