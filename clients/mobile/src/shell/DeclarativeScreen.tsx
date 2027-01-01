// Native React Native renderer for declarative `Helyx.UI` v1 screens.
// Uses pre-compiled `DESIGN.md` components (zero downloaded executable code),
// native per-tab stack navigation for `list.detail_screen`, native `<Sheet>`
// forms with dirty-draft preservation, and typed `ui.action` submission.

import * as Clipboard from "expo-clipboard";
import * as Linking from "expo-linking";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
  Alert,
  Pressable,
  RefreshControl,
  ScrollView,
  Switch,
  TextInput,
  View,
} from "react-native";
import type { ScreenParams } from "../../../shared/screenNav";
import {
  buildFormSubmitParams,
  filterListItems,
  initialFormValues,
  isSafeExternalUrl,
  makeRequestId,
  mergeFormDraft,
  parseUiActionOutcome,
  parseUiRenderReply,
  validateFormLocally,
  type UiAction,
  type UiActionCall,
  type UiField,
  type UiFieldValue,
  type UiFormNode,
  type UiListItem,
  type UiListNode,
  type UiNode,
  type UiRenderReply,
  type UiScreenMeta,
  type UiSheetAction,
} from "../../../shared/ui";
import { resolveUiFallbackText } from "../../../shared/uiFallback";
import { useTheme } from "../theme/ThemeProvider";
import { radius, TOUCH } from "../theme/tokens";
import type { ShellContext } from "./contributions";
import { mobileUiIcon } from "./declarativeIcons";
import { Icon } from "./Icon";
import { Markdown } from "./Markdown";
import { Button, Rule, Segmented, Sheet, T } from "./ui";

const RENDER_TIMEOUT_MS = 15_000;
const ACTION_TIMEOUT_MS = 15_000;

function mergeParams(base?: ScreenParams, extra?: Record<string, unknown>): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  if (base) {
    for (const [k, v] of Object.entries(base)) out[k] = v;
  }
  if (extra) {
    for (const [k, v] of Object.entries(extra)) {
      if (v !== undefined) out[k] = v;
    }
  }
  return out;
}

function stableParamsKey(params?: ScreenParams | Record<string, unknown>): string {
  if (!params) return "";
  return JSON.stringify(
    Object.keys(params)
      .sort()
      .map((k) => [k, (params as Record<string, unknown>)[k]]),
  );
}

function findFirstList(children: readonly UiNode[]): UiListNode | null {
  for (const child of children) {
    if (child.type === "list") return child as UiListNode;
    if (child.type === "section") {
      const nested = findFirstList((child as Extract<UiNode, { type: "section" }>).children);
      if (nested) return nested;
    }
  }
  return null;
}

interface MobileActionHandlers {
  screenId: string;
  ctx: ShellContext;
  busy: boolean;
  onAction: (act: UiAction) => void;
  onSearchServer: (paramName: string, query: string) => void;
  onLoadMore: (cursor: string) => void;
  loadingMore: boolean;
  appendedItems: UiListItem[];
  nextCursorOverride?: string | null;
  onFormSuccess: (opts: {
    closeSheet: boolean;
    refresh: boolean;
    toast?: string;
    navigate?: { screen: string; params?: ScreenParams };
  }) => void;
  onCloseSheet?: () => void;
}

function ActionButton({
  action,
  busy,
  onPress,
  compact = false,
}: {
  action: UiAction;
  busy: boolean;
  onPress: () => void;
  compact?: boolean;
}) {
  const tone = "tone" in action ? action.tone : undefined;
  const disabled = busy || (action.type === "action" && action.disabled === true);
  const kind = tone === "danger" ? "you" : tone === "info" || tone === "success" ? "ink" : "quiet";
  return (
    <Button
      label={action.label}
      kind={kind}
      icon={mobileUiIcon(action.icon)}
      disabled={disabled}
      height={compact ? 36 : TOUCH}
      onPress={onPress}
    />
  );
}

function MobileDeclarativeForm({
  form,
  defaultScreenId,
  ctx,
  onSuccess,
  onCancel,
  inSheet = false,
}: {
  form: UiFormNode;
  defaultScreenId: string;
  ctx: ShellContext;
  onSuccess: MobileActionHandlers["onFormSuccess"];
  onCancel?: () => void;
  inSheet?: boolean;
}) {
  const { c } = useTheme();
  const [draft, setDraft] = useState<Record<string, UiFieldValue>>(() => initialFormValues(form));
  const dirtyRef = useRef<Set<string>>(new Set());
  const prevFormIdRef = useRef<string>(form.id);
  const [errors, setErrors] = useState<Record<string, string>>({});
  const [banner, setBanner] = useState<string | null>(null);
  const [submitting, setSubmitting] = useState(false);

  useEffect(() => {
    if (prevFormIdRef.current !== form.id) {
      prevFormIdRef.current = form.id;
      dirtyRef.current = new Set();
      setDraft(initialFormValues(form));
      setErrors({});
      setBanner(null);
      return;
    }
    setDraft((prev) => mergeFormDraft(prev, dirtyRef.current, form));
  }, [form]);

  const setField = (name: string, value: UiFieldValue) => {
    dirtyRef.current.add(name);
    setDraft((prev) => ({ ...prev, [name]: value }));
    setErrors((prev) => {
      if (!Object.prototype.hasOwnProperty.call(prev, name)) return prev;
      const next = { ...prev };
      delete next[name];
      return next;
    });
  };

  const handleSubmit = async () => {
    if (submitting) return;
    const localErrors = validateFormLocally(form, draft);
    if (Object.keys(localErrors).length > 0) {
      setErrors(localErrors);
      setBanner(null);
      return;
    }
    setSubmitting(true);
    setErrors({});
    setBanner(null);
    try {
      const raw = await ctx.store.bridge.invoke(
        "ui.action",
        {
          screen: form.screen ?? defaultScreenId,
          action: form.action,
          params: buildFormSubmitParams(form, draft),
          request_id: makeRequestId(),
        },
        { timeoutMs: ACTION_TIMEOUT_MS },
      );
      const outcome = parseUiActionOutcome(raw);
      if (!outcome) {
        setBanner("Unexpected response from server.");
        return;
      }
      if (outcome.status === "ok") {
        dirtyRef.current = new Set();
        setDraft(initialFormValues(form));
        onSuccess({
          closeSheet: outcome.close_sheet ?? inSheet,
          refresh: outcome.refresh !== false,
          toast: outcome.toast,
          navigate: outcome.navigate,
        });
        return;
      }
      if (outcome.status === "invalid") {
        setErrors(outcome.errors);
        setBanner(outcome.message ?? null);
        return;
      }
      if (outcome.status === "conflict") {
        if (outcome.errors) setErrors(outcome.errors);
        setBanner(outcome.message);
      }
    } catch (err) {
      setBanner(err instanceof Error ? err.message : String(err));
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <View style={{ gap: 14 }}>
      {form.title ? <T variant="title">{form.title}</T> : null}
      {banner ? (
        <View style={{ padding: 12, borderRadius: radius.block, backgroundColor: c.youSoft, borderWidth: 1, borderColor: c.you }}>
          <T variant="ui" tone="youInk">
            {banner}
          </T>
        </View>
      ) : null}
      {form.fields.map((field) => (
        <MobileFieldRow
          key={field.name}
          field={field}
          value={draft[field.name]}
          error={errors[field.name]}
          disabled={submitting}
          onChange={(v) => setField(field.name, v)}
        />
      ))}
      <View style={{ flexDirection: "row", justifyContent: "flex-end", gap: 10, paddingTop: 4 }}>
        {onCancel ? (
          <Button label={form.cancel_label ?? "Cancel"} kind="quiet" disabled={submitting} onPress={onCancel} />
        ) : null}
        <Button
          label={submitting ? "Saving…" : (form.submit_label ?? "Save")}
          kind={form.tone === "danger" ? "you" : "ink"}
          disabled={submitting}
          onPress={() => void handleSubmit()}
        />
      </View>
    </View>
  );
}

function MobileFieldRow({
  field,
  value,
  error,
  disabled,
  onChange,
}: {
  field: UiField;
  value: UiFieldValue;
  error?: string;
  disabled: boolean;
  onChange: (value: UiFieldValue) => void;
}) {
  const { c } = useTheme();
  const inputStyle = {
    borderWidth: 1,
    borderColor: error ? c.you : c.line,
    borderRadius: radius.button,
    backgroundColor: c.float,
    color: c.ink,
    paddingHorizontal: 12,
    paddingVertical: 10,
    minHeight: TOUCH,
    fontSize: 15,
  };

  if (field.type === "toggle") {
    return (
      <View style={{ gap: 4 }}>
        <View style={{ flexDirection: "row", alignItems: "center", justifyContent: "space-between", minHeight: TOUCH }}>
          <T variant="ui">{field.label}</T>
          <Switch value={Boolean(value)} disabled={disabled} onValueChange={(v) => onChange(v)} />
        </View>
        {field.help && !error ? (
          <T variant="meta" tone="ink3">
            {field.help}
          </T>
        ) : null}
        {error ? (
          <T variant="meta" tone="youInk">
            {error}
          </T>
        ) : null}
      </View>
    );
  }

  return (
    <View style={{ gap: 6 }}>
      <T variant="label" tone="ink2">
        {field.required ? `${field.label} *` : field.label}
      </T>
      {field.type === "text" || field.type === "date" ? (
        <TextInput
          style={inputStyle}
          value={value == null ? "" : String(value)}
          placeholder={field.placeholder ?? (field.type === "date" ? "YYYY-MM-DD" : undefined)}
          placeholderTextColor={c.ink3}
          editable={!disabled}
          onChangeText={(t) => onChange(t)}
        />
      ) : null}
      {field.type === "textarea" ? (
        <TextInput
          style={[inputStyle, { minHeight: 96, textAlignVertical: "top" }]}
          multiline
          value={value == null ? "" : String(value)}
          placeholder={field.placeholder}
          placeholderTextColor={c.ink3}
          editable={!disabled}
          onChangeText={(t) => onChange(t)}
        />
      ) : null}
      {field.type === "number" ? (
        <TextInput
          style={inputStyle}
          keyboardType="numeric"
          value={value == null ? "" : String(value)}
          placeholder={field.placeholder}
          placeholderTextColor={c.ink3}
          editable={!disabled}
          onChangeText={(t) => onChange(t)}
        />
      ) : null}
      {field.type === "segmented" && field.options ? (
        <Segmented
          value={String(value ?? "")}
          options={field.options}
          onChange={(v) => {
            if (!disabled) onChange(v);
          }}
        />
      ) : null}
      {field.type === "select" && field.options ? (
        <View style={{ borderWidth: 1, borderColor: c.rule, borderRadius: radius.block, overflow: "hidden", backgroundColor: c.float }}>
          {field.options.map((opt, idx) => {
            const selected = String(value ?? "") === opt.value;
            return (
              <View key={opt.value}>
                {idx > 0 ? <Rule /> : null}
                <Pressable
                  disabled={disabled}
                  onPress={() => onChange(opt.value)}
                  style={{
                    minHeight: TOUCH,
                    paddingHorizontal: 12,
                    flexDirection: "row",
                    alignItems: "center",
                    justifyContent: "space-between",
                    backgroundColor: selected ? c.hoverF : "transparent",
                  }}
                >
                  <T variant="ui">{opt.label}</T>
                  {selected ? <Icon name="check" color={c.ink} /> : null}
                </Pressable>
              </View>
            );
          })}
        </View>
      ) : null}
      {field.help && !error ? (
        <T variant="meta" tone="ink3">
          {field.help}
        </T>
      ) : null}
      {error ? (
        <T variant="meta" tone="youInk">
          {error}
        </T>
      ) : null}
    </View>
  );
}

function MobileListBlock({ node, handlers }: { node: UiListNode; handlers: MobileActionHandlers }) {
  const { c } = useTheme();
  const [localQuery, setLocalQuery] = useState(node.search_query ?? "");
  const serverSearch = Boolean(node.search_param || (node.searchable && node.next));
  const timerRef = useRef<ReturnType<typeof setTimeout> | null>(null);

  useEffect(() => {
    if (typeof node.search_query === "string") setLocalQuery(node.search_query);
  }, [node.search_query]);

  useEffect(
    () => () => {
      if (timerRef.current) clearTimeout(timerRef.current);
    },
    [],
  );

  const combinedItems = useMemo(() => {
    if (handlers.appendedItems.length === 0) return node.items;
    const seen = new Set(node.items.map((i) => i.id));
    return [...node.items, ...handlers.appendedItems.filter((i) => !seen.has(i.id))];
  }, [node.items, handlers.appendedItems]);

  const visibleItems = useMemo(
    () => (node.searchable && !serverSearch ? filterListItems(combinedItems, localQuery) : combinedItems),
    [node.searchable, serverSearch, combinedItems, localQuery],
  );

  const nextCursor = handlers.nextCursorOverride !== undefined ? handlers.nextCursorOverride : node.next;

  const handleQueryChange = (val: string) => {
    setLocalQuery(val);
    if (!serverSearch) return;
    if (timerRef.current) clearTimeout(timerRef.current);
    timerRef.current = setTimeout(() => {
      handlers.onSearchServer(node.search_param ?? "q", val);
    }, 150);
  };

  return (
    <View style={{ gap: 10 }}>
      {node.searchable ? (
        <View
          style={{
            flexDirection: "row",
            alignItems: "center",
            gap: 8,
            minHeight: TOUCH,
            paddingHorizontal: 12,
            borderRadius: radius.button,
            borderWidth: 1,
            borderColor: c.line,
            backgroundColor: c.float,
          }}
        >
          <Icon name="search" color={c.ink3} />
          <TextInput
            style={{ flex: 1, color: c.ink, fontSize: 15 }}
            placeholder="Search…"
            placeholderTextColor={c.ink3}
            value={localQuery}
            onChangeText={handleQueryChange}
            onSubmitEditing={() => {
              if (serverSearch) {
                if (timerRef.current) clearTimeout(timerRef.current);
                handlers.onSearchServer(node.search_param ?? "q", localQuery);
              }
            }}
          />
        </View>
      ) : null}

      {visibleItems.length === 0 ? (
        <View
          style={{
            padding: 24,
            borderRadius: radius.block,
            borderWidth: 1,
            borderColor: c.rule,
            backgroundColor: c.block,
            alignItems: "center",
            gap: 8,
          }}
        >
          <T variant="label">{node.empty_title ?? "Nothing here yet"}</T>
          {node.empty_body ? (
            <T variant="body" tone="ink2" style={{ textAlign: "center" }}>
              {node.empty_body}
            </T>
          ) : null}
          {node.actions && node.actions.length > 0 ? (
            <View style={{ flexDirection: "row", flexWrap: "wrap", gap: 8, paddingTop: 4 }}>
              {node.actions.map((a, i) => (
                <ActionButton key={i} action={a} busy={handlers.busy} onPress={() => handlers.onAction(a)} />
              ))}
            </View>
          ) : null}
        </View>
      ) : (
        <View
          style={{
            borderRadius: radius.block,
            borderWidth: 1,
            borderColor: c.rule,
            backgroundColor: c.float,
            overflow: "hidden",
          }}
        >
          {visibleItems.map((item, idx) => {
            const detailScreen = node.detail_screen;
            const icon = mobileUiIcon(item.icon);
            return (
              <View key={item.id}>
                {idx > 0 ? <Rule /> : null}
                <View style={{ flexDirection: "row", alignItems: "center" }}>
                  <Pressable
                    disabled={!detailScreen}
                    onPress={() => {
                      if (detailScreen) {
                        handlers.ctx.openScreen(detailScreen, item.params ?? { id: item.id });
                      }
                    }}
                    style={({ pressed }) => ({
                      flex: 1,
                      minHeight: TOUCH + 8,
                      paddingHorizontal: 14,
                      paddingVertical: 10,
                      flexDirection: "row",
                      alignItems: "center",
                      gap: 10,
                      backgroundColor: pressed && detailScreen ? c.hoverF : "transparent",
                    })}
                  >
                    {icon ? <Icon name={icon} color={c.ink2} /> : null}
                    <View style={{ flex: 1, gap: 2 }}>
                      <T variant="ui" numberOfLines={1}>
                        {item.title}
                      </T>
                      {item.subtitle ? (
                        <T variant="meta" tone="ink2" numberOfLines={2}>
                          {item.subtitle}
                        </T>
                      ) : null}
                    </View>
                    {item.badge != null ? (
                      <View style={{ paddingHorizontal: 8, paddingVertical: 2, borderRadius: 999, backgroundColor: c.block }}>
                        <T variant="meta" tone="ink2">
                          {String(item.badge)}
                        </T>
                      </View>
                    ) : null}
                    {item.meta ? (
                      <T variant="meta" tone="ink3">
                        {item.meta}
                      </T>
                    ) : null}
                    {detailScreen ? <Icon name="chevronRight" size={14} color={c.ink3} /> : null}
                  </Pressable>
                  {item.actions && item.actions.length > 0 ? (
                    <View style={{ flexDirection: "row", gap: 6, paddingRight: 10 }}>
                      {item.actions.map((a, i) => (
                        <ActionButton key={i} action={a} busy={handlers.busy} compact onPress={() => handlers.onAction(a)} />
                      ))}
                    </View>
                  ) : null}
                </View>
              </View>
            );
          })}
        </View>
      )}

      {nextCursor ? (
        <Button
          label={handlers.loadingMore ? "Loading…" : "Load more"}
          kind="quiet"
          disabled={handlers.loadingMore}
          onPress={() => handlers.onLoadMore(nextCursor)}
        />
      ) : null}
    </View>
  );
}

function MobileRenderNode({ node, handlers }: { node: UiNode; handlers: MobileActionHandlers }) {
  const { c } = useTheme();
  switch (node.type) {
    case "section": {
      const sec = node as Extract<UiNode, { type: "section" }>;
      return (
        <View style={{ gap: 10 }}>
          <View style={{ flexDirection: "row", alignItems: "center", justifyContent: "space-between", gap: 8 }}>
            <View style={{ flex: 1 }}>
              <T variant="label">{sec.title}</T>
              {sec.subtitle ? (
                <T variant="meta" tone="ink2">
                  {sec.subtitle}
                </T>
              ) : null}
            </View>
            {sec.actions && sec.actions.length > 0 ? (
              <View style={{ flexDirection: "row", gap: 6 }}>
                {sec.actions.map((a, i) => (
                  <ActionButton key={i} action={a} busy={handlers.busy} compact onPress={() => handlers.onAction(a)} />
                ))}
              </View>
            ) : null}
          </View>
          {sec.children.map((child, i) => (
            <MobileRenderNode key={(child as { id?: string }).id ?? i} node={child} handlers={handlers} />
          ))}
        </View>
      );
    }

    case "list":
      return <MobileListBlock node={node as UiListNode} handlers={handlers} />;

    case "form":
      return (
        <MobileDeclarativeForm
          form={node as UiFormNode}
          defaultScreenId={handlers.screenId}
          ctx={handlers.ctx}
          onSuccess={handlers.onFormSuccess}
          onCancel={handlers.onCloseSheet}
          inSheet={Boolean(handlers.onCloseSheet)}
        />
      );

    case "stat": {
      const stat = node as Extract<UiNode, { type: "stat" }>;
      const icon = mobileUiIcon(stat.icon);
      return (
        <View
          style={{
            padding: 14,
            borderRadius: radius.block,
            borderWidth: 1,
            borderColor: c.rule,
            backgroundColor: c.block,
            gap: 4,
          }}
        >
          <View style={{ flexDirection: "row", alignItems: "center", gap: 6 }}>
            {icon ? <Icon name={icon} size={14} color={c.ink2} /> : null}
            <T variant="meta" tone="ink2">
              {stat.label}
            </T>
          </View>
          <T variant="title">{stat.value}</T>
          {stat.delta ? (
            <T variant="meta" tone="ink3">
              {stat.delta}
            </T>
          ) : null}
        </View>
      );
    }

    case "key_value": {
      const kv = node as Extract<UiNode, { type: "key_value" }>;
      return (
        <View
          style={{
            borderRadius: radius.block,
            borderWidth: 1,
            borderColor: c.rule,
            backgroundColor: c.float,
            overflow: "hidden",
          }}
        >
          {kv.title ? (
            <View style={{ paddingHorizontal: 14, paddingVertical: 8, backgroundColor: c.block }}>
              <T variant="meta" tone="ink2">
                {kv.title}
              </T>
            </View>
          ) : null}
          {kv.items.map((item, idx) => (
            <View key={idx}>
              {idx > 0 || kv.title ? <Rule /> : null}
              <View style={{ flexDirection: "row", justifyContent: "space-between", gap: 12, paddingHorizontal: 14, paddingVertical: 10 }}>
                <T variant="ui" tone="ink2">
                  {item.label}
                </T>
                <T variant={item.mono ? "code" : "ui"} style={{ flexShrink: 1, textAlign: "right" }}>
                  {item.value}
                </T>
              </View>
            </View>
          ))}
        </View>
      );
    }

    case "markdown": {
      const md = node as Extract<UiNode, { type: "markdown" }>;
      return <Markdown text={md.text} />;
    }

    case "callout": {
      const callout = node as Extract<UiNode, { type: "callout" }>;
      const warm = callout.tone === "warning" || callout.tone === "danger";
      return (
        <View
          style={{
            padding: 14,
            borderRadius: radius.block,
            borderWidth: 1,
            borderColor: warm ? c.you : c.rule,
            backgroundColor: warm ? c.youSoft : c.block,
            gap: 6,
          }}
        >
          <T variant="label" tone={warm ? "youInk" : "ink"}>
            {callout.title}
          </T>
          <T variant="body" tone={warm ? "youInk" : "ink2"}>
            {callout.body}
          </T>
          {callout.actions && callout.actions.length > 0 ? (
            <View style={{ flexDirection: "row", flexWrap: "wrap", gap: 8, paddingTop: 4 }}>
              {callout.actions.map((a, i) => (
                <ActionButton key={i} action={a} busy={handlers.busy} compact onPress={() => handlers.onAction(a)} />
              ))}
            </View>
          ) : null}
        </View>
      );
    }

    case "empty": {
      const empty = node as Extract<UiNode, { type: "empty" }>;
      const icon = mobileUiIcon(empty.icon);
      return (
        <View
          style={{
            padding: 28,
            borderRadius: radius.block,
            borderWidth: 1,
            borderColor: c.rule,
            backgroundColor: c.block,
            alignItems: "center",
            gap: 8,
          }}
        >
          {icon ? <Icon name={icon} size={20} color={c.ink2} /> : null}
          <T variant="label">{empty.title}</T>
          {empty.body ? (
            <T variant="body" tone="ink2" style={{ textAlign: "center" }}>
              {empty.body}
            </T>
          ) : null}
          {empty.actions && empty.actions.length > 0 ? (
            <View style={{ flexDirection: "row", flexWrap: "wrap", gap: 8, paddingTop: 4 }}>
              {empty.actions.map((a, i) => (
                <ActionButton key={i} action={a} busy={handlers.busy} onPress={() => handlers.onAction(a)} />
              ))}
            </View>
          ) : null}
        </View>
      );
    }

    default:
      return (
        <View style={{ padding: 12, borderRadius: radius.block, backgroundColor: c.block }}>
          <T variant="body" tone="ink2">
            {resolveUiFallbackText(node)}
          </T>
        </View>
      );
  }
}

export function MobileDeclarativeScreenView({
  screenId,
  initialTopics,
  ctx,
}: {
  screenId: string;
  initialTopics: readonly string[];
  ctx: ShellContext;
}) {
  const { c } = useTheme();
  const routeParams = ctx.route?.params;
  const routeParamsKey = stableParamsKey(routeParams);

  const [reply, setReply] = useState<UiRenderReply | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [refreshing, setRefreshing] = useState(false);
  const [queryOverride, setQueryOverride] = useState<Record<string, string>>({});
  const [appendedItems, setAppendedItems] = useState<UiListItem[]>([]);
  const [nextCursorOverride, setNextCursorOverride] = useState<string | null | undefined>(undefined);
  const [loadingMore, setLoadingMore] = useState(false);
  const [activeSheet, setActiveSheet] = useState<UiSheetAction | null>(null);
  const [actionBusy, setActionBusy] = useState(false);

  const renderSeqRef = useRef(0);
  const queryKey = stableParamsKey(queryOverride);
  const topics = reply?.topics ?? initialTopics;
  const topicsKey = topics.join("\u0000");

  const fetchScreen = useCallback(async () => {
    const seq = ++renderSeqRef.current;
    try {
      const params = mergeParams(routeParams, queryOverride);
      const raw = await ctx.store.bridge.invoke(
        "ui.render",
        { screen: screenId, params },
        { timeoutMs: RENDER_TIMEOUT_MS },
      );
      if (seq !== renderSeqRef.current) return;
      const parsed = parseUiRenderReply(raw);
      if (!parsed) {
        setError("Unsupported screen payload.");
        setLoading(false);
        setRefreshing(false);
        return;
      }
      setReply(parsed);
      setAppendedItems([]);
      setNextCursorOverride(undefined);
      setError(null);
      setLoading(false);
      setRefreshing(false);
    } catch (err) {
      if (seq !== renderSeqRef.current) return;
      setError(err instanceof Error ? err.message : String(err));
      setLoading(false);
      setRefreshing(false);
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [ctx.store, screenId, routeParamsKey, queryKey]);

  useEffect(() => {
    setLoading(true);
    void fetchScreen();
  }, [fetchScreen]);

  useEffect(() => {
    if (topics.length === 0) return;
    return ctx.store.subscribeChanges(topics, () => {
      void fetchScreen();
    });
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [ctx.store, topicsKey, fetchScreen]);

  const executeActionCall = useCallback(
    async (act: UiActionCall) => {
      if (actionBusy) return;
      setActionBusy(true);
      try {
        const raw = await ctx.store.bridge.invoke(
          "ui.action",
          {
            screen: act.screen ?? screenId,
            action: act.action,
            params: act.params ?? {},
            request_id: makeRequestId(),
          },
          { timeoutMs: ACTION_TIMEOUT_MS },
        );
        const outcome = parseUiActionOutcome(raw);
        if (!outcome) {
          ctx.toast("Unexpected action response.");
          return;
        }
        if (outcome.status === "ok") {
          if (outcome.toast) ctx.toast(outcome.toast);
          if (outcome.close_sheet) setActiveSheet(null);
          if (outcome.navigate) ctx.openScreen(outcome.navigate.screen, outcome.navigate.params);
          if (outcome.refresh !== false) void fetchScreen();
        } else if (outcome.status === "conflict") {
          ctx.toast(outcome.message);
        } else if (outcome.status === "invalid") {
          const first = Object.values(outcome.errors)[0];
          ctx.toast(outcome.message ?? first ?? "Invalid action input.");
        }
      } catch (err) {
        ctx.toast(err instanceof Error ? err.message : String(err));
      } finally {
        setActionBusy(false);
      }
    },
    [actionBusy, ctx, screenId, fetchScreen],
  );

  const handleAction = useCallback(
    (act: UiAction) => {
      switch (act.type) {
        case "action":
          if (act.confirm) {
            Alert.alert(act.confirm.title, act.confirm.body ?? "", [
              { text: "Cancel", style: "cancel" },
              {
                text: act.confirm.confirm_label ?? "Confirm",
                style: act.confirm.tone === "danger" ? "destructive" : "default",
                onPress: () => void executeActionCall(act),
              },
            ]);
          } else {
            void executeActionCall(act);
          }
          return;
        case "navigate":
          ctx.openScreen(act.screen, act.params);
          return;
        case "sheet":
          setActiveSheet(act);
          return;
        case "open_chat":
          ctx.openChat({ prompt: act.prompt, newThread: act.new_thread });
          return;
        case "copy":
          void Clipboard.setStringAsync(act.text).then(
            () => ctx.toast(act.toast ?? "Copied"),
            () => ctx.toast("Could not copy to clipboard."),
          );
          return;
        case "open_url":
          if (isSafeExternalUrl(act.url)) {
            void Linking.openURL(act.url).catch(() => ctx.toast("Could not open link."));
          } else {
            ctx.toast("Blocked unsafe URL.");
          }
          return;
      }
    },
    [ctx, executeActionCall],
  );

  const handleLoadMore = useCallback(
    async (cursor: string) => {
      if (loadingMore) return;
      const seq = renderSeqRef.current;
      setLoadingMore(true);
      try {
        const params = mergeParams(routeParams, { ...queryOverride, cursor });
        const raw = await ctx.store.bridge.invoke(
          "ui.render",
          { screen: screenId, params },
          { timeoutMs: RENDER_TIMEOUT_MS },
        );
        if (seq !== renderSeqRef.current) return;
        const parsed = parseUiRenderReply(raw);
        if (!parsed) return;
        const nextList = findFirstList(parsed.tree.children);
        if (nextList) {
          setAppendedItems((prev) => {
            const seen = new Set(prev.map((i) => i.id));
            return [...prev, ...nextList.items.filter((i) => !seen.has(i.id))];
          });
          setNextCursorOverride(nextList.next ?? null);
        }
      } catch (err) {
        ctx.toast(err instanceof Error ? err.message : String(err));
      } finally {
        setLoadingMore(false);
      }
    },
    [loadingMore, routeParams, queryOverride, ctx, screenId],
  );

  if (loading && !reply) {
    return (
      <View style={{ flex: 1, padding: 24, justifyContent: "center", alignItems: "center", backgroundColor: c.stage }}>
        <T variant="meta" tone="ink3">
          Loading…
        </T>
      </View>
    );
  }

  if (error && !reply) {
    return (
      <View style={{ flex: 1, padding: 20, gap: 12, backgroundColor: c.stage }}>
        <View style={{ padding: 14, borderRadius: radius.block, backgroundColor: c.youSoft, borderWidth: 1, borderColor: c.you, gap: 6 }}>
          <T variant="label" tone="youInk">
            Could not load screen
          </T>
          <T variant="body" tone="youInk">
            {error}
          </T>
        </View>
        <Button label="Retry" kind="quiet" onPress={() => void fetchScreen()} />
      </View>
    );
  }

  if (!reply) return null;

  const { tree } = reply;
  const handlers: MobileActionHandlers = {
    screenId,
    ctx,
    busy: actionBusy,
    onAction: handleAction,
    onSearchServer: (paramName, query) => {
      setQueryOverride((prev) => ({ ...prev, [paramName]: query }));
    },
    onLoadMore: (cursor) => void handleLoadMore(cursor),
    loadingMore,
    appendedItems,
    nextCursorOverride,
    onFormSuccess: ({ closeSheet, refresh, toast, navigate }) => {
      if (closeSheet) setActiveSheet(null);
      if (toast) ctx.toast(toast);
      if (navigate) ctx.openScreen(navigate.screen, navigate.params);
      if (refresh) void fetchScreen();
    },
  };

  return (
    <View style={{ flex: 1, backgroundColor: c.stage }}>
      <ScrollView
        contentContainerStyle={{ padding: 16, paddingBottom: 32, gap: 14 }}
        refreshControl={
          <RefreshControl
            refreshing={refreshing}
            onRefresh={() => {
              setRefreshing(true);
              void fetchScreen();
            }}
          />
        }
      >
        <View style={{ gap: 6 }}>
          {tree.subtitle ? (
            <T variant="body" tone="ink2">
              {tree.subtitle}
            </T>
          ) : null}
          {tree.actions && tree.actions.length > 0 ? (
            <View style={{ flexDirection: "row", flexWrap: "wrap", gap: 8 }}>
              {tree.actions.map((a, i) => (
                <ActionButton key={i} action={a} busy={actionBusy} onPress={() => handleAction(a)} />
              ))}
            </View>
          ) : null}
        </View>
        {error ? (
          <View style={{ padding: 12, borderRadius: radius.block, backgroundColor: c.youSoft, borderWidth: 1, borderColor: c.you }}>
            <T variant="ui" tone="youInk">
              {error}
            </T>
          </View>
        ) : null}
        {tree.children.map((child, idx) => (
          <MobileRenderNode key={(child as { id?: string }).id ?? idx} node={child} handlers={handlers} />
        ))}
      </ScrollView>

      <Sheet
        visible={activeSheet !== null}
        onClose={() => setActiveSheet(null)}
        title={activeSheet?.title ?? activeSheet?.label}
      >
        {activeSheet ? (
          <View style={{ padding: 16 }}>
            <MobileRenderNode
              node={activeSheet.content}
              handlers={{ ...handlers, onCloseSheet: () => setActiveSheet(null) }}
            />
          </View>
        ) : null}
      </Sheet>
    </View>
  );
}

export function createMobileDeclarativeScreenComponent(meta: UiScreenMeta) {
  return function MobileDeclarativeScreen({ ctx }: { ctx: ShellContext }) {
    return <MobileDeclarativeScreenView screenId={meta.id} initialTopics={meta.topics} ctx={ctx} />;
  };
}
