// Native React Native renderer for declarative `Helyx.UI` v1 screens.
// Uses pre-compiled `DESIGN.md` components (zero downloaded executable code),
// live-updated `<Sheet>` forms with dirty-draft preservation, per-list pagination,
// idempotent retries, and native per-tab stack navigation for `list.detail_screen`.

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
  findListByKey,
  findSheetByKey,
  initialFormValues,
  isDefiniteServerError,
  isSafeExternalUrl,
  listKeyOf,
  makeRequestId,
  mergeFormDraft,
  nodePathSegment,
  parseUiActionOutcome,
  parseUiRenderReply,
  sheetActionKey,
  sheetContentPath,
  validateFormLocally,
  type ListPaginationState,
  type UiAction,
  type UiActionCall,
  type UiField,
  type UiFieldValue,
  type UiFormNode,
  type UiListNode,
  type UiNode,
  type UiRenderReply,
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
const INITIAL_RENDER_RETRY_MS = 1_000;
const MAX_RENDER_RETRY_MS = 10_000;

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

interface FormBaseSnapshot {
  screen: string | undefined;
  action: string;
  params: Record<string, unknown>;
}

function sameFormRecordIdentity(base: FormBaseSnapshot, incoming: UiFormNode): boolean {
  if (base.screen !== incoming.screen || base.action !== incoming.action) return false;
  const inParams = incoming.params ?? {};
  const keys = new Set([...Object.keys(base.params), ...Object.keys(inParams)]);
  for (const k of keys) {
    if (k === "rev" || k === "version" || k === "etag") continue;
    if (base.params[k] !== inParams[k]) return false;
  }
  return true;
}

interface MobileActionHandlers {
  screenId: string;
  ctx: ShellContext;
  busy: boolean;
  rendering: boolean;
  queryMismatch: boolean;
  onAction: (act: UiAction, ownerPath: string, actionIndex: number) => void;
  onSearchServer: (paramName: string, query: string) => void;
  onLoadMore: (targetListKey: string, cursor: string) => void;
  loadingMoreKey: string | null;
  paginationByList: Record<string, ListPaginationState>;
  onRefresh: () => void;
  onFormSuccess: (opts: {
    sheetInstance?: number;
    closeSheet: boolean;
    refresh: boolean;
    toast?: string;
    navigate?: { screen: string; params?: ScreenParams };
  }) => void;
  onCloseSheet?: () => void;
  sheetInstance?: number;
  sheetLive?: boolean;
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
  onRefresh,
  onCancel,
  inSheet = false,
  sheetInstance,
  sheetLive = true,
}: {
  form: UiFormNode;
  defaultScreenId: string;
  ctx: ShellContext;
  onSuccess: MobileActionHandlers["onFormSuccess"];
  onRefresh?: () => void;
  onCancel?: () => void;
  inSheet?: boolean;
  sheetInstance?: number;
  sheetLive?: boolean;
}) {
  const { c } = useTheme();
  const [draft, setDraft] = useState<Record<string, UiFieldValue>>(() => initialFormValues(form));
  const latestFormRef = useRef<UiFormNode>(form);
  latestFormRef.current = form;
  const baseRef = useRef<FormBaseSnapshot>({
    screen: form.screen,
    action: form.action,
    params: form.params ?? {},
  });
  const awaitingPostSaveRefreshRef = useRef(false);
  const [awaitingPostSaveRefresh, setAwaitingPostSaveRefresh] = useState(false);
  const dirtyRef = useRef<Set<string>>(new Set());
  const [hasDirty, setHasDirty] = useState(false);
  const prevFormIdRef = useRef<string>(form.id);
  const submittingRef = useRef(false);
  const pendingReqRef = useRef<{ key: string; id: string } | null>(null);
  const [errors, setErrors] = useState<Record<string, string>>({});
  const [banner, setBanner] = useState<{ kind: "invalid" | "conflict" | "error"; message: string } | null>(null);
  const [submitting, setSubmitting] = useState(false);

  useEffect(() => {
    if (prevFormIdRef.current !== form.id) {
      prevFormIdRef.current = form.id;
      dirtyRef.current = new Set();
      setHasDirty(false);
      baseRef.current = { screen: form.screen, action: form.action, params: form.params ?? {} };
      awaitingPostSaveRefreshRef.current = false;
      setAwaitingPostSaveRefresh(false);
      pendingReqRef.current = null;
      setDraft(initialFormValues(form));
      setErrors({});
      setBanner(null);
      return;
    }
    if (awaitingPostSaveRefreshRef.current) {
      awaitingPostSaveRefreshRef.current = false;
      setAwaitingPostSaveRefresh(false);
      if (dirtyRef.current.size === 0 || sameFormRecordIdentity(baseRef.current, form)) {
        baseRef.current = { screen: form.screen, action: form.action, params: form.params ?? {} };
        setDraft((prev) => mergeFormDraft(prev, dirtyRef.current, form));
      }
      return;
    }
    if (dirtyRef.current.size === 0) {
      baseRef.current = { screen: form.screen, action: form.action, params: form.params ?? {} };
      setDraft((prev) => mergeFormDraft(prev, dirtyRef.current, form));
      return;
    }
    const inParams = form.params ?? {};
    if (
      baseRef.current.screen === form.screen &&
      baseRef.current.action === form.action &&
      stableParamsKey(inParams) === stableParamsKey(baseRef.current.params)
    ) {
      setDraft((prev) => mergeFormDraft(prev, dirtyRef.current, form));
    }
  }, [form]);

  const reloadLatest = () => {
    if (inSheet && !sheetLive) {
      onCancel?.();
      onRefresh?.();
      ctx.toast("Reloaded — reopen the item to continue editing.");
      return;
    }
    const latest = latestFormRef.current;
    dirtyRef.current = new Set();
    setHasDirty(false);
    awaitingPostSaveRefreshRef.current = false;
    setAwaitingPostSaveRefresh(false);
    baseRef.current = { screen: latest.screen, action: latest.action, params: latest.params ?? {} };
    pendingReqRef.current = null;
    setDraft(initialFormValues(latest));
    setErrors({});
    setBanner(null);
    onRefresh?.();
  };

  const setField = (name: string, value: UiFieldValue) => {
    dirtyRef.current.add(name);
    setHasDirty(true);
    pendingReqRef.current = null;
    setDraft((prev) => ({ ...prev, [name]: value }));
    setErrors((prev) => {
      if (!Object.prototype.hasOwnProperty.call(prev, name)) return prev;
      const next = { ...prev };
      delete next[name];
      return next;
    });
  };

  const handleSubmit = async () => {
    if (submittingRef.current || (awaitingPostSaveRefreshRef.current && dirtyRef.current.size === 0)) return;
    const localErrors = validateFormLocally(form, draft);
    if (Object.keys(localErrors).length > 0) {
      setErrors(localErrors);
      setBanner(null);
      return;
    }
    const targetScreen = baseRef.current.screen ?? defaultScreenId;
    const targetAction = baseRef.current.action;
    const submitParams = buildFormSubmitParams(form, draft, baseRef.current.params);
    const submitKey = `${targetScreen}:${targetAction}:${JSON.stringify(submitParams)}`;
    const reqId =
      pendingReqRef.current && pendingReqRef.current.key === submitKey
        ? pendingReqRef.current.id
        : makeRequestId();
    pendingReqRef.current = { key: submitKey, id: reqId };

    submittingRef.current = true;
    setSubmitting(true);
    setErrors({});
    setBanner(null);
    try {
      const raw = await ctx.store.bridge.invoke(
        "ui.action",
        {
          screen: targetScreen,
          action: targetAction,
          params: submitParams,
          request_id: reqId,
        },
        { timeoutMs: ACTION_TIMEOUT_MS },
      );
      const outcome = parseUiActionOutcome(raw);
      if (!outcome) {
        setBanner({ kind: "error", message: "Unexpected response from server." });
        return;
      }
      pendingReqRef.current = null;
      if (outcome.status === "ok") {
        const shouldRefresh = outcome.refresh !== false;
        dirtyRef.current = new Set();
        setHasDirty(false);
        if (shouldRefresh) {
          awaitingPostSaveRefreshRef.current = true;
          setAwaitingPostSaveRefresh(true);
        } else {
          const latest = latestFormRef.current;
          baseRef.current = { screen: latest.screen, action: latest.action, params: latest.params ?? {} };
          setDraft(initialFormValues(latest));
        }
        onSuccess({
          sheetInstance,
          closeSheet: outcome.close_sheet ?? inSheet,
          refresh: shouldRefresh,
          toast: outcome.toast,
          navigate: outcome.navigate,
        });
        return;
      }
      if (outcome.status === "invalid") {
        setErrors(outcome.errors);
        setBanner(outcome.message ? { kind: "invalid", message: outcome.message } : null);
        return;
      }
      if (outcome.status === "conflict") {
        if (outcome.errors) setErrors(outcome.errors);
        setBanner({ kind: "conflict", message: outcome.message });
      }
    } catch (err) {
      if (isDefiniteServerError(err)) pendingReqRef.current = null;
      setBanner({ kind: "error", message: err instanceof Error ? err.message : String(err) });
    } finally {
      submittingRef.current = false;
      setSubmitting(false);
    }
  };

  const submitDisabled = submitting || (awaitingPostSaveRefresh && !hasDirty);

  return (
    <View style={{ gap: 14 }}>
      {form.title ? <T variant="title">{form.title}</T> : null}
      {banner ? (
        <View style={{ padding: 12, borderRadius: radius.block, backgroundColor: c.youSoft, borderWidth: 1, borderColor: c.you, gap: 8 }}>
          <T variant="ui" tone="youInk">
            {banner.message}
          </T>
          {banner.kind === "conflict" ? (
            <View style={{ flexDirection: "row" }}>
              <Button label="Reload latest" kind="quiet" height={36} disabled={submitting} onPress={reloadLatest} />
            </View>
          ) : null}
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
          disabled={submitDisabled}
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

function MobileListBlock({
  node,
  nodePath,
  handlers,
}: {
  node: UiListNode;
  nodePath: string;
  handlers: MobileActionHandlers;
}) {
  const { c } = useTheme();
  const key = listKeyOf(node, nodePath);
  const [localQuery, setLocalQuery] = useState(node.search_query ?? "");
  const userEditedRef = useRef(false);
  const latchedServerSearchRef = useRef(Boolean(node.search_param || (node.searchable && node.next)));
  if (node.search_param || (node.searchable && node.next)) {
    latchedServerSearchRef.current = true;
  }
  const serverSearch = latchedServerSearchRef.current;
  const timerRef = useRef<ReturnType<typeof setTimeout> | null>(null);

  useEffect(() => {
    if (!userEditedRef.current && typeof node.search_query === "string") {
      setLocalQuery(node.search_query);
    }
  }, [node.search_query]);

  useEffect(
    () => () => {
      if (timerRef.current) clearTimeout(timerRef.current);
    },
    [],
  );

  const pageState = Object.prototype.hasOwnProperty.call(handlers.paginationByList, key)
    ? handlers.paginationByList[key]
    : undefined;

  const combinedItems = useMemo(() => {
    const extra = pageState?.items ?? [];
    if (extra.length === 0) return node.items;
    const seen = new Set(node.items.map((i) => i.id));
    return [...node.items, ...extra.filter((i) => !seen.has(i.id))];
  }, [node.items, pageState?.items]);

  const visibleItems = useMemo(
    () => (node.searchable && !serverSearch ? filterListItems(combinedItems, localQuery) : combinedItems),
    [node.searchable, serverSearch, combinedItems, localQuery],
  );

  const nextCursor = pageState ? pageState.next : (node.next ?? null);
  const isLoadingThisList = handlers.loadingMoreKey === key;

  const handleQueryChange = (val: string) => {
    userEditedRef.current = true;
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
                <ActionButton key={i} action={a} busy={handlers.busy} onPress={() => handlers.onAction(a, nodePath, i)} />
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
                        <ActionButton
                          key={i}
                          action={a}
                          busy={handlers.busy}
                          compact
                          onPress={() => handlers.onAction(a, `${key}:item:${item.id}`, i)}
                        />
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
          label={isLoadingThisList ? "Loading…" : "Load more"}
          kind="quiet"
          disabled={isLoadingThisList || handlers.rendering || handlers.queryMismatch || handlers.loadingMoreKey !== null}
          onPress={() => handlers.onLoadMore(key, nextCursor)}
        />
      ) : null}
    </View>
  );
}

function MobileRenderNode({
  node,
  nodePath,
  handlers,
}: {
  node: UiNode;
  nodePath: string;
  handlers: MobileActionHandlers;
}) {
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
                  <ActionButton key={i} action={a} busy={handlers.busy} compact onPress={() => handlers.onAction(a, nodePath, i)} />
                ))}
              </View>
            ) : null}
          </View>
          {sec.children.map((child, i) => {
            const seg = nodePathSegment(child, i, sec.children);
            return (
              <MobileRenderNode
                key={seg}
                node={child}
                nodePath={`${nodePath}/${seg}`}
                handlers={handlers}
              />
            );
          })}
        </View>
      );
    }

    case "list":
      return <MobileListBlock node={node as UiListNode} nodePath={nodePath} handlers={handlers} />;

    case "form":
      return (
        <MobileDeclarativeForm
          form={node as UiFormNode}
          defaultScreenId={handlers.screenId}
          ctx={handlers.ctx}
          onSuccess={handlers.onFormSuccess}
          onRefresh={handlers.onRefresh}
          onCancel={handlers.onCloseSheet}
          inSheet={Boolean(handlers.onCloseSheet)}
          sheetInstance={handlers.sheetInstance}
          sheetLive={handlers.sheetLive}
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
                <ActionButton key={i} action={a} busy={handlers.busy} compact onPress={() => handlers.onAction(a, nodePath, i)} />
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
                <ActionButton key={i} action={a} busy={handlers.busy} onPress={() => handlers.onAction(a, nodePath, i)} />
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
  getScreenTopics,
  ctx,
}: {
  screenId: string;
  initialTopics: readonly string[];
  getScreenTopics?: (id: string) => readonly string[];
  ctx: ShellContext;
}) {
  const { c } = useTheme();
  const routeParams = ctx.route?.params;
  const routeParamsKey = stableParamsKey(routeParams);

  const [reply, setReply] = useState<UiRenderReply | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [rendering, setRendering] = useState(false);
  const [refreshing, setRefreshing] = useState(false);
  const [queryOverride, setQueryOverride] = useState<Record<string, string>>({});
  const [paginationByList, setPaginationByList] = useState<Record<string, ListPaginationState>>({});
  const [loadingMoreKey, setLoadingMoreKey] = useState<string | null>(null);
  const [queryMismatch, setQueryMismatch] = useState(false);
  const [activeSheetRefState, setActiveSheetRefState] = useState<{
    key: string;
    instance: number;
    snapshot: UiSheetAction;
  } | null>(null);
  const [sheetNotice, setSheetNotice] = useState<string | null>(null);
  const [actionBusy, setActionBusy] = useState(false);

  const mountedRef = useRef(true);
  const retryTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const retryDelayRef = useRef(INITIAL_RENDER_RETRY_MS);
  const clearRetryTimer = useCallback(() => {
    if (retryTimerRef.current !== null) {
      clearTimeout(retryTimerRef.current);
      retryTimerRef.current = null;
    }
  }, []);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      clearRetryTimer();
    };
  }, [clearRetryTimer]);

  const routeParamsRef = useRef(routeParams);
  routeParamsRef.current = routeParams;
  const queryOverrideRef = useRef(queryOverride);
  queryOverrideRef.current = queryOverride;
  const paginationByListRef = useRef(paginationByList);
  paginationByListRef.current = paginationByList;
  const activeSheetStateRef = useRef(activeSheetRefState);
  activeSheetStateRef.current = activeSheetRefState;
  const sheetInstanceCounterRef = useRef(0);
  const actionBusyRef = useRef(false);
  const pendingActionReqRef = useRef<{ key: string; id: string } | null>(null);

  const queryVersionRef = useRef(0);
  const renderGenRef = useRef(0);
  const renderedParamsRef = useRef<Record<string, unknown>>({});
  const renderedQueryKeyRef = useRef<string | null>(null);
  const inFlightRef = useRef(false);
  const dirtyRef = useRef(false);

  const queryKey = stableParamsKey(queryOverride);
  const baseTopics = reply?.topics ?? (getScreenTopics ? getScreenTopics(screenId) : initialTopics);
  const subscribedTopics = useMemo(
    () => Array.from(new Set(["helyx.product", ...baseTopics])),
    [baseTopics],
  );
  const topicsKey = subscribedTopics.join("\u0000");
  const prevSubscribedTopicsRef = useRef<Set<string>>(new Set(subscribedTopics));

  const drainRender = useCallback(async () => {
    if (!mountedRef.current) return;
    clearRetryTimer();
    if (inFlightRef.current) {
      dirtyRef.current = true;
      return;
    }
    inFlightRef.current = true;
    setRendering(true);
    try {
      do {
        dirtyRef.current = false;
        const myQueryVersion = queryVersionRef.current;
        const params = mergeParams(routeParamsRef.current, queryOverrideRef.current);
        const appliedQueryKey = stableParamsKey(queryOverrideRef.current);
        try {
          const raw = await ctx.store.bridge.invoke(
            "ui.render",
            { screen: screenId, params },
            { timeoutMs: RENDER_TIMEOUT_MS },
          );
          if (!mountedRef.current) return;
          if (myQueryVersion !== queryVersionRef.current) {
            dirtyRef.current = true;
            continue;
          }
          const parsed = parseUiRenderReply(raw);
          if (!parsed) {
            setError("Unsupported screen payload.");
            setLoading(false);
            setRefreshing(false);
            continue;
          }
          retryDelayRef.current = INITIAL_RENDER_RETRY_MS;
          renderGenRef.current += 1;
          renderedParamsRef.current = params;
          renderedQueryKeyRef.current = appliedQueryKey;
          setQueryMismatch(false);
          setReply(parsed);
          setPaginationByList({});
          setError(null);
          setLoading(false);
          setRefreshing(false);
        } catch (err) {
          if (!mountedRef.current) return;
          if (myQueryVersion !== queryVersionRef.current) {
            dirtyRef.current = true;
            continue;
          }
          setError(err instanceof Error ? err.message : String(err));
          setLoading(false);
          setRefreshing(false);
          if (!isDefiniteServerError(err) && !dirtyRef.current && mountedRef.current) {
            const delay = retryDelayRef.current;
            retryDelayRef.current = Math.min(delay * 2, MAX_RENDER_RETRY_MS);
            clearRetryTimer();
            retryTimerRef.current = setTimeout(() => {
              retryTimerRef.current = null;
              void drainRender();
            }, delay);
          }
        }
      } while (dirtyRef.current && mountedRef.current);
    } finally {
      inFlightRef.current = false;
      if (mountedRef.current) setRendering(false);
    }
  }, [ctx.store, screenId, clearRetryTimer]);

  useEffect(() => {
    queryVersionRef.current += 1;
    renderGenRef.current += 1;
    retryDelayRef.current = INITIAL_RENDER_RETRY_MS;
    clearRetryTimer();
    setPaginationByList({});
    setQueryMismatch(renderedQueryKeyRef.current !== null && renderedQueryKeyRef.current !== queryKey);
    setLoading((prev) => (reply === null ? true : prev));
    void drainRender();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [screenId, routeParamsKey, queryKey, drainRender, clearRetryTimer]);

  useEffect(() => {
    const prev = prevSubscribedTopicsRef.current;
    const hasNewTopic = subscribedTopics.some((t) => !prev.has(t));
    prevSubscribedTopicsRef.current = new Set(subscribedTopics);
    const unsub = ctx.store.subscribeChanges(subscribedTopics, () => {
      void drainRender();
    });
    if (hasNewTopic) void drainRender();
    return unsub;
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [ctx.store, topicsKey, drainRender]);

  const liveSheet: UiSheetAction | null = useMemo(() => {
    if (!activeSheetRefState || !reply) return null;
    return findSheetByKey(reply.tree, activeSheetRefState.key, paginationByList);
  }, [activeSheetRefState, reply, paginationByList]);

  const { resolvedSheet, sheetLive } = useMemo(() => {
    if (!activeSheetRefState) return { resolvedSheet: null as UiSheetAction | null, sheetLive: false };
    if (!liveSheet) return { resolvedSheet: activeSheetRefState.snapshot, sheetLive: false };
    if (activeSheetRefState.snapshot.content.type === "form") {
      const snapForm = activeSheetRefState.snapshot.content as UiFormNode;
      if (liveSheet.content.type !== "form") {
        return { resolvedSheet: activeSheetRefState.snapshot, sheetLive: false };
      }
      const liveForm = liveSheet.content as UiFormNode;
      const snapBase: FormBaseSnapshot = {
        screen: snapForm.screen,
        action: snapForm.action,
        params: snapForm.params ?? {},
      };
      if (liveForm.id !== snapForm.id || !sameFormRecordIdentity(snapBase, liveForm)) {
        return { resolvedSheet: activeSheetRefState.snapshot, sheetLive: false };
      }
    }
    return { resolvedSheet: liveSheet, sheetLive: true };
  }, [activeSheetRefState, liveSheet]);

  const surfaceFeedback = useCallback(
    (msg: string) => {
      if (activeSheetStateRef.current) setSheetNotice(msg);
      ctx.toast(msg);
    },
    [ctx],
  );

  const executeActionCall = useCallback(
    async (act: UiActionCall) => {
      if (actionBusyRef.current) return;
      const startSheetInstance = activeSheetStateRef.current?.instance;
      const targetScreen = act.screen ?? screenId;
      const actionKey = `${targetScreen}:${act.action}:${JSON.stringify(act.params ?? {})}`;
      const reqId =
        pendingActionReqRef.current && pendingActionReqRef.current.key === actionKey
          ? pendingActionReqRef.current.id
          : makeRequestId();
      pendingActionReqRef.current = { key: actionKey, id: reqId };

      actionBusyRef.current = true;
      setActionBusy(true);
      setSheetNotice(null);
      try {
        const raw = await ctx.store.bridge.invoke(
          "ui.action",
          {
            screen: targetScreen,
            action: act.action,
            params: act.params ?? {},
            request_id: reqId,
          },
          { timeoutMs: ACTION_TIMEOUT_MS },
        );
        const outcome = parseUiActionOutcome(raw);
        if (!outcome) {
          surfaceFeedback("Unexpected action response.");
          return;
        }
        pendingActionReqRef.current = null;
        if (outcome.status === "ok") {
          const ownsClose =
            outcome.close_sheet === true &&
            startSheetInstance !== undefined &&
            activeSheetStateRef.current?.instance === startSheetInstance;
          const ownsRoute =
            mountedRef.current &&
            (startSheetInstance !== undefined
              ? activeSheetStateRef.current?.instance === startSheetInstance
              : activeSheetStateRef.current === null);
          if (ownsClose) {
            setActiveSheetRefState(null);
            setSheetNotice(null);
          }
          if (ownsRoute) {
            if (outcome.toast) ctx.toast(outcome.toast);
            if (outcome.navigate) ctx.openScreen(outcome.navigate.screen, outcome.navigate.params);
          }
          if (outcome.refresh !== false && mountedRef.current) void drainRender();
        } else if (outcome.status === "conflict") {
          surfaceFeedback(outcome.message);
        } else if (outcome.status === "invalid") {
          const first = Object.values(outcome.errors)[0];
          surfaceFeedback(outcome.message ?? first ?? "Invalid action input.");
        }
      } catch (err) {
        if (isDefiniteServerError(err)) pendingActionReqRef.current = null;
        surfaceFeedback(err instanceof Error ? err.message : String(err));
      } finally {
        actionBusyRef.current = false;
        if (mountedRef.current) setActionBusy(false);
      }
    },
    [ctx, screenId, drainRender, surfaceFeedback],
  );

  const handleAction = useCallback(
    (act: UiAction, ownerPath: string, actionIndex: number) => {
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
        case "sheet": {
          const instance = ++sheetInstanceCounterRef.current;
          setSheetNotice(null);
          setActiveSheetRefState({
            key: sheetActionKey(ownerPath, actionIndex, act.id),
            instance,
            snapshot: act,
          });
          return;
        }
        case "open_chat":
          ctx.openChat({ prompt: act.prompt, newThread: act.new_thread });
          return;
        case "copy":
          void Clipboard.setStringAsync(act.text).then(
            () => ctx.toast(act.toast ?? "Copied"),
            () => surfaceFeedback("Could not copy to clipboard."),
          );
          return;
        case "open_url":
          if (isSafeExternalUrl(act.url)) {
            void Linking.openURL(act.url).catch(() => surfaceFeedback("Could not open link."));
          } else {
            surfaceFeedback("Blocked unsafe URL.");
          }
          return;
      }
    },
    [ctx, executeActionCall, surfaceFeedback],
  );

  const handleLoadMore = useCallback(
    async (targetListKey: string, cursor: string) => {
      if (loadingMoreKey !== null || inFlightRef.current || queryMismatch) return;
      const myRenderGen = renderGenRef.current;
      const myQueryVersion = queryVersionRef.current;
      setLoadingMoreKey(targetListKey);
      try {
        const params = { ...renderedParamsRef.current, cursor };
        const raw = await ctx.store.bridge.invoke(
          "ui.render",
          { screen: screenId, params },
          { timeoutMs: RENDER_TIMEOUT_MS },
        );
        if (
          !mountedRef.current ||
          myRenderGen !== renderGenRef.current ||
          myQueryVersion !== queryVersionRef.current
        ) {
          return;
        }
        const parsed = parseUiRenderReply(raw);
        if (!parsed) return;
        const nextList = findListByKey(parsed.tree, targetListKey, paginationByListRef.current);
        if (nextList) {
          setPaginationByList((prev) => {
            const existing = prev[targetListKey]?.items ?? [];
            const seen = new Set(existing.map((i) => i.id));
            return {
              ...prev,
              [targetListKey]: {
                items: [...existing, ...nextList.items.filter((i) => !seen.has(i.id))],
                next: nextList.next ?? null,
              },
            };
          });
        }
      } catch (err) {
        ctx.toast(err instanceof Error ? err.message : String(err));
      } finally {
        if (mountedRef.current) setLoadingMoreKey(null);
      }
    },
    [loadingMoreKey, queryMismatch, ctx, screenId],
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
        <Button label="Retry" kind="quiet" onPress={() => void drainRender()} />
      </View>
    );
  }

  if (!reply) return null;

  const { tree } = reply;
  const handlers: MobileActionHandlers = {
    screenId,
    ctx,
    busy: actionBusy,
    rendering,
    queryMismatch,
    onAction: handleAction,
    onSearchServer: (paramName, query) => {
      setQueryOverride((prev) => ({ ...prev, [paramName]: query }));
    },
    onLoadMore: (listKey, cursor) => void handleLoadMore(listKey, cursor),
    loadingMoreKey,
    paginationByList,
    onRefresh: () => void drainRender(),
    onFormSuccess: ({ sheetInstance, closeSheet, refresh, toast, navigate }) => {
      const ownsClose =
        closeSheet &&
        sheetInstance !== undefined &&
        activeSheetStateRef.current?.instance === sheetInstance;
      const ownsRoute =
        mountedRef.current &&
        (sheetInstance !== undefined
          ? activeSheetStateRef.current?.instance === sheetInstance
          : activeSheetStateRef.current === null);
      if (ownsClose) {
        setActiveSheetRefState(null);
        setSheetNotice(null);
      }
      if (ownsRoute) {
        if (toast) ctx.toast(toast);
        if (navigate) ctx.openScreen(navigate.screen, navigate.params);
      }
      if (refresh && mountedRef.current) void drainRender();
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
              void drainRender();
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
                <ActionButton key={i} action={a} busy={actionBusy} onPress={() => handleAction(a, "root", i)} />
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
        {tree.children.map((child, idx) => {
          const seg = nodePathSegment(child, idx, tree.children);
          return (
            <MobileRenderNode
              key={seg}
              node={child}
              nodePath={`root/${seg}`}
              handlers={handlers}
            />
          );
        })}
      </ScrollView>

      <Sheet
        visible={activeSheetRefState !== null && resolvedSheet !== null}
        onClose={() => {
          setActiveSheetRefState(null);
          setSheetNotice(null);
        }}
        title={resolvedSheet?.title ?? resolvedSheet?.label}
      >
        {activeSheetRefState && resolvedSheet ? (
          <View key={activeSheetRefState.instance} style={{ padding: 16, gap: 12 }}>
            {sheetNotice ? (
              <View style={{ padding: 10, borderRadius: radius.block, backgroundColor: c.youSoft, borderWidth: 1, borderColor: c.you }}>
                <T variant="ui" tone="youInk">
                  {sheetNotice}
                </T>
              </View>
            ) : null}
            <MobileRenderNode
              node={resolvedSheet.content}
              nodePath={sheetContentPath(activeSheetRefState.key)}
              handlers={{
                ...handlers,
                sheetInstance: activeSheetRefState.instance,
                sheetLive,
                onCloseSheet: () => {
                  setActiveSheetRefState(null);
                  setSheetNotice(null);
                },
              }}
            />
          </View>
        ) : null}
      </Sheet>
    </View>
  );
}
