// A visual of the agent: its page in a sandboxed WebView, under a neutral
// header with its title and an Expand control. A build without the WebView
// shows the title and the fallback text.

import { useMemo, useState, type ComponentType } from "react";
import { Pressable, View } from "react-native";
import { frameDocument, frameHeight, frameMayLoad, frameTokens } from "../lib/htmlFrame";
import { useTheme } from "../theme/ThemeProvider";
import { radius } from "../theme/tokens";
import { Icon } from "./Icon";
import { T } from "./ui";

type WebViewProps = Record<string, unknown>;

/** The WebView component, or null when this build or runtime has none. */
function loadWebView(): ComponentType<WebViewProps> | null {
  try {
    const mod = require("react-native-webview") as { WebView?: ComponentType<WebViewProps> } | undefined;
    return mod?.WebView ?? null;
  } catch {
    return null;
  }
}

let webView: ComponentType<WebViewProps> | null | undefined;

export function HtmlBlock({ title, html, height, text }: { title: string; html: string; height?: number; text: string }) {
  const { c, dark } = useTheme();
  const [expanded, setExpanded] = useState(false);
  if (webView === undefined) webView = loadWebView();
  const Frame = webView;
  const base = frameHeight(height);
  const shown = expanded ? Math.min(base * 2, 1600) : base;
  const source = useMemo(() => ({ html: frameDocument(html, frameTokens(c), dark ? "dark" : "light"), baseUrl: "about:blank" }), [html, c, dark]);
  return (
    <View style={{ backgroundColor: c.float, borderColor: c.line, borderWidth: 1, borderRadius: radius.block, overflow: "hidden" }}>
      <View style={{ flexDirection: "row", alignItems: "center", gap: 8, paddingHorizontal: 12, minHeight: 40, borderBottomColor: c.rule, borderBottomWidth: Frame ? 1 : 0 }}>
        <T variant="label" tone="ink2" numberOfLines={1} style={{ flex: 1 }}>
          {title}
        </T>
        {Frame ? (
          <Pressable accessibilityRole="button" accessibilityState={{ expanded }} hitSlop={12} onPress={() => setExpanded((e) => !e)} style={{ flexDirection: "row", alignItems: "center", gap: 4 }}>
            <Icon name={expanded ? "chevronDown" : "chevronRight"} size={14} color={c.ink3} />
            <T variant="meta" tone="ink2">
              {expanded ? "Collapse" : "Expand"}
            </T>
          </Pressable>
        ) : null}
      </View>
      {Frame ? (
        <Frame
          source={source}
          // Allow all origins into `onShouldStartLoadWithRequest` so react-native-webview
          // does not hand non-whitelisted URLs to `Linking.openURL()` before `frameMayLoad` rejects them.
          originWhitelist={["*"]}
          javaScriptEnabled
          domStorageEnabled={false}
          allowFileAccess={false}
          allowFileAccessFromFileURLs={false}
          allowUniversalAccessFromFileURLs={false}
          allowsLinkPreview={false}
          mixedContentMode="never"
          setSupportMultipleWindows={false}
          javaScriptCanOpenWindowsAutomatically={false}
          onShouldStartLoadWithRequest={(request: { url: string }) => frameMayLoad(request.url)}
          scrollEnabled
          style={{ height: shown, backgroundColor: c.float }}
        />
      ) : (
        <View style={{ paddingHorizontal: 12, paddingBottom: 12 }}>
          <T variant="meta" tone="ink3">
            {text}
          </T>
        </View>
      )}
    </View>
  );
}
