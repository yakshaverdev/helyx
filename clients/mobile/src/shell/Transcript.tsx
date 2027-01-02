// The transcript: prompts as tonal blocks on the right, answers as plain
// prose, the tool calls of a stretch folded into one work group, the stream
// with an ultramarine caret, and one footer line for each finished turn.

import { memo, useMemo, useState } from "react";
import { Pressable, View } from "react-native";
import { parseUiChatBlock } from "../../../shared/ui";
import { isSupportedUiVersion, resolveUiFallbackText } from "../../../shared/uiFallback";
import { formatDuration } from "../lib/attention";
import { footerLabel, workLabel, type ToolRow, type TranscriptItem, type TurnSummary } from "../lib/transcript";
import type { BlockView } from "../lib/types";
import { useTheme } from "../theme/ThemeProvider";
import { radius, TOUCH } from "../theme/tokens";
import { blockViewOf, useProducts, type ShellContext, type TurnFact } from "./contributions";
import { MobileDeclarativeBlockView } from "./DeclarativeScreen";
import { HtmlBlock } from "./HtmlBlock";
import { Icon } from "./Icon";
import { AgentRing, Caret } from "./Marks";
import { Markdown } from "./Markdown";
import { T } from "./ui";

export interface TranscriptActions {
  openInspector: (id: string, focus: string) => void;
  openMenu: (title: string, items: TurnFact["menu"]) => void;
}

export function TranscriptItemView({ item, ctx, workingMs, actions }: { item: TranscriptItem; ctx: ShellContext; workingMs: number | null; actions: TranscriptActions }) {
  const { c } = useTheme();
  switch (item.kind) {
    case "prompt":
      return (
        <View style={{ alignSelf: "flex-end", maxWidth: "86%", backgroundColor: c.block, borderRadius: radius.block, paddingHorizontal: 14, paddingVertical: 10 }}>
          <T variant="body" selectable>
            {item.text}
          </T>
        </View>
      );
    case "prose":
      return (
        <View>
          <Markdown text={item.text} />
          {item.streaming ? <Caret /> : null}
        </View>
      );
    case "work":
      return <WorkGroup tools={item.tools} running={item.running} ms={item.running ? workingMs : null} />;
    case "block":
      return <BlockItem block={item.block} />;
    case "footer":
      return <Footer turn={item.turn} ctx={ctx} actions={actions} />;
    case "notice":
      return (
        <T variant="meta" tone="ink3">
          {item.text}
        </T>
      );
  }
}

function WorkGroup({ tools, running, ms }: { tools: ToolRow[]; running: boolean; ms: number | null }) {
  const { c } = useTheme();
  const [open, setOpen] = useState(false);
  return (
    <View>
      <Pressable accessibilityRole="button" accessibilityState={{ expanded: open }} onPress={() => setOpen((v) => !v)} style={{ minHeight: TOUCH - 8, flexDirection: "row", alignItems: "center", gap: 8 }}>
        {running ? <AgentRing /> : <Icon name={open ? "chevronDown" : "chevronRight"} size={12} color={c.ink3} />}
        <T variant="meta" tone={running ? "agent" : "ink3"}>
          {workLabel(running, tools.length, ms, formatDuration)}
        </T>
      </Pressable>
      {open ? (
        <View style={{ paddingLeft: 20, gap: 4, paddingBottom: 4 }}>
          {tools.map((t) => (
            <View key={t.id} style={{ gap: 4 }}>
              <View style={{ flexDirection: "row", gap: 8, alignItems: "center" }}>
                {t.running ? <AgentRing size={8} /> : null}
                <T variant="mono" tone={t.error ? "delInk" : "ink2"}>
                  {t.name}
                </T>
                <T variant="mono" tone="ink3" numberOfLines={1} style={{ flex: 1 }}>
                  {t.argument}
                </T>
              </View>
              {t.running && t.progressText ? (
                <View style={{ backgroundColor: c.block, borderRadius: radius.block, paddingHorizontal: 10, paddingVertical: 6, maxHeight: 132, overflow: "hidden", justifyContent: "flex-end" }}>
                  <T variant="mono" tone="ink3">
                    {t.progressText}
                  </T>
                </View>
              ) : null}
            </View>
          ))}
        </View>
      ) : null}
    </View>
  );
}

function CodeTraceBlock({ block }: { block: Extract<BlockView, { type: "code_trace" }> }) {
  const { c } = useTheme();
  const [open, setOpen] = useState(false);
  return (
    <View style={{ backgroundColor: c.block, borderRadius: radius.block, paddingHorizontal: 12, paddingVertical: 8 }}>
      <Pressable
        accessibilityRole="button"
        accessibilityState={{ expanded: open }}
        onPress={() => setOpen((v) => !v)}
        style={{ minHeight: TOUCH - 12, flexDirection: "row", alignItems: "center", gap: 8 }}
      >
        <Icon name={open ? "chevronDown" : "chevronRight"} size={12} color={c.ink3} />
        <T variant="mono" tone={block.failed > 0 ? "delInk" : "ink2"} style={{ flex: 1 }}>
          Code Mode · {block.text}
        </T>
      </Pressable>
      {open && block.calls.length > 0 ? (
        <View style={{ paddingLeft: 20, gap: 4, paddingTop: 4 }}>
          {block.calls.map((row) => (
            <View key={row.name} style={{ flexDirection: "row", justifyContent: "space-between", gap: 8 }}>
              <T variant="mono" tone="ink2">
                {row.name}
                {row.count > 1 ? ` ×${row.count}` : ""}
              </T>
              <T variant="mono" tone={row.error > 0 ? "delInk" : "ink3"}>
                {row.error > 0 ? `${row.ok} ok, ${row.error} err` : "ok"} · {row.ms} ms
              </T>
            </View>
          ))}
        </View>
      ) : null}
    </View>
  );
}

const BlockItem = memo(function BlockItem({ block }: { block: BlockView }) {
  const { c } = useTheme();
  const products = useProducts();
  const parsedUi = useMemo(
    () =>
      block.type === "ui" && isSupportedUiVersion(block.version)
        ? parseUiChatBlock(block.version, block.block)
        : null,
    [block],
  );
  if (block.type === "html") return <HtmlBlock title={block.title || block.text} html={block.html} height={block.height} text={block.text} />;
  if (block.type === "code_trace") return <CodeTraceBlock block={block} />;
  if (block.type === "ui") {
    if (isSupportedUiVersion(block.version)) {
      const View_ = blockViewOf(products, "ui");
      if (View_) return <View_ block={block} />;
      if (parsedUi) {
        return <MobileDeclarativeBlockView block={parsedUi} fallbackText={resolveUiFallbackText(block.block, block.text)} />;
      }
    }
    const fallback = resolveUiFallbackText(block.block, block.text);
    return (
      <View style={{ backgroundColor: c.block, borderRadius: radius.block, padding: 12 }}>
        <T variant="body" tone="ink2">{fallback}</T>
      </View>
    );
  }
  const View_ = blockViewOf(products, block.type);
  if (View_) return <View_ block={block} />;
  if (!block.text) return null;
  return (
    <View style={{ backgroundColor: c.block, borderRadius: radius.block, padding: 12 }}>
      <T variant="code">{block.text}</T>
    </View>
  );
});

function Footer({ turn, ctx, actions }: { turn: TurnSummary; ctx: ShellContext; actions: TranscriptActions }) {
  const products = useProducts();
  const facts = products.flatMap((p) => p.turnFacts?.(turn, ctx) ?? []);
  return (
    <View style={{ flexDirection: "row", flexWrap: "wrap", alignItems: "center" }}>
      <T variant="meta" tone="ink3">
        {footerLabel(turn, formatDuration)}
      </T>
      {facts.map((f) => (
        <View key={f.key} style={{ flexDirection: "row", alignItems: "center" }}>
          <T variant="meta" tone="ink3">
            {" · "}
          </T>
          {f.opens || f.menu ? (
            <Pressable
              accessibilityRole="button"
              hitSlop={12}
              onPress={() => (f.opens ? actions.openInspector(f.opens.inspector, f.opens.focus) : actions.openMenu(f.menu!.title, f.menu))}
            >
              <T variant="meta" tone="ink2" style={{ textDecorationLine: "underline" }}>
                {f.text}
              </T>
            </Pressable>
          ) : (
            <T variant="meta" tone="ink3">
              {f.text}
            </T>
          )}
        </View>
      ))}
    </View>
  );
}
