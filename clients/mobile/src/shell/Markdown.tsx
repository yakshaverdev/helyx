// Readable prose for the phone: paragraphs, inline code in mono on `block`,
// and fenced code blocks that scroll sideways and do not wrap. Lists and
// headings stay as text: the phone reads them well as they are.

import { ScrollView, View } from "react-native";
import { useTheme } from "../theme/ThemeProvider";
import { radius } from "../theme/tokens";
import { T } from "./ui";

type Part = { kind: "text"; text: string } | { kind: "code"; text: string; lang: string };

export function splitFences(text: string): Part[] {
  const parts: Part[] = [];
  const fence = /```([^\n`]*)\n([\s\S]*?)(?:```|$)/g;
  let at = 0;
  for (let m = fence.exec(text); m; m = fence.exec(text)) {
    if (m.index > at) parts.push({ kind: "text", text: text.slice(at, m.index).trim() });
    parts.push({ kind: "code", lang: m[1].trim(), text: m[2].replace(/\n$/, "") });
    at = fence.lastIndex;
  }
  if (at < text.length) parts.push({ kind: "text", text: text.slice(at).trim() });
  return parts.filter((p) => p.kind === "code" || p.text);
}

function Inline({ text }: { text: string }) {
  const { c } = useTheme();
  const bits = text.split(/(`[^`\n]+`)/g);
  return (
    <T variant="body" selectable>
      {bits.map((b, i) =>
        b.startsWith("`") && b.endsWith("`") && b.length > 2 ? (
          <T key={i} variant="code" style={{ backgroundColor: c.block }}>
            {` ${b.slice(1, -1)} `}
          </T>
        ) : (
          b.replace(/\*\*([^*]+)\*\*/g, "$1")
        ),
      )}
    </T>
  );
}

export function Markdown({ text }: { text: string }) {
  const { c } = useTheme();
  return (
    <View style={{ gap: 10 }}>
      {splitFences(text).map((p, i) =>
        p.kind === "code" ? (
          <ScrollView key={i} horizontal showsHorizontalScrollIndicator={false} style={{ backgroundColor: c.block, borderRadius: radius.block }} contentContainerStyle={{ padding: 12 }}>
            <T variant="code" selectable>
              {p.text}
            </T>
          </ScrollView>
        ) : (
          p.text.split(/\n{2,}/).map((para, j) => <Inline key={`${i}-${j}`} text={para} />)
        ),
      )}
    </View>
  );
}
