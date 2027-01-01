// Thin React Native renderer for declarative `Helyx.UI` v1 screens.
// Delegates all screen/form lifecycle, pagination, reload, sheet ownership, and
// idempotency to the shared `createDeclarativeScreenController` and
// `createDeclarativeFormController` in `clients/shared/ui/controller.ts`.

import * as Clipboard from "expo-clipboard";
import * as Linking from "expo-linking";
import { useEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import {
  Alert,
  Pressable,
  RefreshControl,
  ScrollView,
  Switch,
  TextInput,
  View,
} from "react-native";
import {
  countSiblingIds,
  createDeclarativeFormController,
  createDeclarativeScreenController,
  filterListItems,
  listKeyOf,
  nodePathSegment,
  sheetContentPath,
  stableParamsKey,
  type DeclarativeFormController,
  type DeclarativeScreenController,
  type FormRefreshResult,
  type FormSuccessEvent,
  type ListPaginationState,
  type UiAction,
  type UiField,
  type UiFieldValue,
  type UiFormNode,
  type UiListNode,
  type UiNode,
} from "../../../shared/ui";
import { resolveUiFallbackText } from "../../../shared/uiFallback";
import { useTheme } from "../theme/ThemeProvider";
import { radius, TOUCH } from "../theme/tokens";
import type { ShellContext } from "./contributions";
import { mobileUiIcon } from "./declarativeIcons";
import { Icon } from "./Icon";
import { Markdown } from "./Markdown";
import { Button, Rule, Segmented, Sheet, T } from "./ui";

interface MobileRenderContext {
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
  onFormSuccess: (opts: FormSuccessEvent) => Promise<FormRefreshResult>;
  onReloadForm: (formPath: string, formId: string) => Promise<FormRefreshResult>;
  onFeedback: (msg: string, expectedSheetInstance?: number) => void;
  onClearSheetNotice: (expectedSheetInstance?: number) => void;
  onCloseSheet?: (expectedInstance?: number) => boolean | void;
  sheetInstance?: number;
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
  const strVal = value === null || value === undefined ? "" : String(value);

  if (field.type === "toggle") {
    return (
      <View style={{ gap: 4 }}>
        <View style={{ flexDirection: "row", alignItems: "center", justifyContent: "space-between", minHeight: TOUCH }}>
          <T variant="ui">{field.label}</T>
          <Switch value={Boolean(value)} disabled={disabled} onValueChange={onChange} />
        </View>
        {field.help && !error ? <T variant="meta" tone="ink3">{field.help}</T> : null}
        {error ? <T variant="meta" tone="youInk">{error}</T> : null}
      </View>
    );
  }

  return (
    <View style={{ gap: 6 }}>
      <T variant="label" tone="ink2">
        {field.label}
        {field.required ? " *" : ""}
      </T>

      {(field.type === "text" || field.type === "number" || field.type === "date") && (
        <TextInput
          style={{
            minHeight: TOUCH,
            paddingHorizontal: 12,
            paddingVertical: 10,
            borderRadius: radius.button,
            borderWidth: 1,
            borderColor: error ? c.you : c.line,
            backgroundColor: c.float,
            color: c.ink,
            fontSize: 15,
          }}
          value={strVal}
          placeholder={field.placeholder ?? (field.type === "date" ? "YYYY-MM-DD" : undefined)}
          placeholderTextColor={c.ink3}
          keyboardType={field.type === "number" ? "numeric" : "default"}
          editable={!disabled}
          onChangeText={onChange}
        />
      )}

      {field.type === "textarea" && (
        <TextInput
          style={{
            minHeight: 96,
            paddingHorizontal: 12,
            paddingVertical: 10,
            borderRadius: radius.button,
            borderWidth: 1,
            borderColor: error ? c.you : c.line,
            backgroundColor: c.float,
            color: c.ink,
            fontSize: 15,
            textAlignVertical: "top",
          }}
          multiline
          value={strVal}
          placeholder={field.placeholder}
          placeholderTextColor={c.ink3}
          editable={!disabled}
          onChangeText={onChange}
        />
      )}

      {field.type === "segmented" && field.options && field.options.length > 0 && (
        <Segmented
          options={field.options}
          value={strVal}
          onChange={(v) => {
            if (!disabled) onChange(v);
          }}
        />
      )}

      {field.type === "select" && field.options && (
        <View style={{ flexDirection: "row", flexWrap: "wrap", gap: 8 }}>
          {field.options.map((opt) => {
            const active = strVal === opt.value;
            return (
              <Pressable
                key={opt.value}
                disabled={disabled}
                onPress={() => onChange(opt.value)}
                style={{
                  paddingHorizontal: 12,
                  paddingVertical: 8,
                  borderRadius: radius.button,
                  borderWidth: 1,
                  borderColor: active ? c.ink : c.line,
                  backgroundColor: active ? c.ink : c.float,
                }}
              >
                <T variant="ui" style={{ color: active ? c.stage : c.ink }}>
                  {opt.label}
                </T>
              </Pressable>
            );
          })}
        </View>
      )}

      {field.help && !error ? <T variant="meta" tone="ink3">{field.help}</T> : null}
      {error ? <T variant="meta" tone="youInk">{error}</T> : null}
    </View>
  );
}

function MobileDeclarativeForm({
  form,
  formPath,
  defaultScreenId,
  ctx,
  onSuccess,
  onReload,
  onFeedback,
  onClearSheetNotice,
  onCancel,
  inSheet = false,
  sheetInstance,
}: {
  form: UiFormNode;
  formPath: string;
  defaultScreenId: string;
  ctx: ShellContext;
  onSuccess: MobileRenderContext["onFormSuccess"];
  onReload: MobileRenderContext["onReloadForm"];
  onFeedback: MobileRenderContext["onFeedback"];
  onClearSheetNotice: MobileRenderContext["onClearSheetNotice"];
  onCancel?: MobileRenderContext["onCloseSheet"];
  inSheet?: boolean;
  sheetInstance?: number;
}) {
  const { c } = useTheme();
  const latestDeps = useRef({ ctx, onSuccess, onReload, onFeedback, onClearSheetNotice, onCancel, defaultScreenId, formPath, inSheet, sheetInstance });
  latestDeps.current = { ctx, onSuccess, onReload, onFeedback, onClearSheetNotice, onCancel, defaultScreenId, formPath, inSheet, sheetInstance };

  const ctrlRef = useRef<DeclarativeFormController | null>(null);
  if (!ctrlRef.current) {
    ctrlRef.current = createDeclarativeFormController({
      initialForm: form,
      formPath,
      defaultScreenId,
      inSheet,
      sheetInstance,
      invoke: (op, params, opts) => latestDeps.current.ctx.store.bridge.invoke(op, params, opts),
      onSuccess: (ev) => latestDeps.current.onSuccess(ev),
      onRefresh: () =>
        latestDeps.current.onReload(latestDeps.current.formPath, ctrlRef.current!.getSnapshot().form.id),
      onCloseSheet: (inst) => latestDeps.current.onCancel?.(inst),
      onClearSheetNotice: (inst) => latestDeps.current.onClearSheetNotice(inst),
      onToast: (msg, inst) => latestDeps.current.onFeedback(msg, inst),
    });
  }
  const ctrl = ctrlRef.current;
  const state = useSyncExternalStore(ctrl.subscribe, ctrl.getSnapshot);

  useEffect(() => {
    ctrl.syncForm(form);
  }, [ctrl, form]);

  const active = state.form;
  return (
    <View style={{ gap: 14 }}>
      {active.title ? <T variant="title">{active.title}</T> : null}
      {state.banner ? (
        <View style={{ padding: 12, borderRadius: radius.block, backgroundColor: c.youSoft, borderWidth: 1, borderColor: c.you, gap: 8 }}>
          <T variant="ui" tone="youInk">
            {state.banner.message}
          </T>
          {state.banner.kind === "conflict" || state.refreshBlocked ? (
            <View style={{ flexDirection: "row" }}>
              <Button
                label="Reload latest"
                kind="quiet"
                height={36}
                disabled={state.submitting}
                onPress={() => void ctrl.reloadLatest()}
              />
            </View>
          ) : null}
        </View>
      ) : null}
      {active.fields.map((field) => (
        <MobileFieldRow
          key={field.name}
          field={field}
          value={state.draft[field.name]}
          error={state.errors[field.name]}
          disabled={state.submitting || state.refreshBlocked}
          onChange={(v) => ctrl.setField(field.name, v)}
        />
      ))}
      <View style={{ flexDirection: "row", justifyContent: "flex-end", gap: 10, paddingTop: 4 }}>
        {onCancel ? (
          <Button label={active.cancel_label ?? "Cancel"} kind="quiet" disabled={state.submitting} onPress={() => onCancel(sheetInstance)} />
        ) : null}
        <Button
          label={state.submitting ? "Saving…" : (active.submit_label ?? "Save")}
          kind={active.tone === "danger" ? "you" : "ink"}
          disabled={state.submitting || state.refreshBlocked}
          onPress={() => void ctrl.submit()}
        />
      </View>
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
  handlers: MobileRenderContext;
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
  handlers: MobileRenderContext;
}) {
  const { c } = useTheme();
  switch (node.type) {
    case "section": {
      const sec = node as Extract<UiNode, { type: "section" }>;
      const counts = countSiblingIds(sec.children);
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
            const seg = nodePathSegment(child, i, counts);
            return <MobileRenderNode key={seg} node={child} nodePath={`${nodePath}/${seg}`} handlers={handlers} />;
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
          formPath={nodePath}
          defaultScreenId={handlers.screenId}
          ctx={handlers.ctx}
          onSuccess={handlers.onFormSuccess}
          onReload={handlers.onReloadForm}
          onFeedback={handlers.onFeedback}
          onClearSheetNotice={handlers.onClearSheetNotice}
          onCancel={handlers.onCloseSheet}
          inSheet={Boolean(handlers.onCloseSheet)}
          sheetInstance={handlers.sheetInstance}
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

  const depsRef = useRef({ ctx, initialTopics, getScreenTopics, screenId });
  depsRef.current = { ctx, initialTopics, getScreenTopics, screenId };

  const ctrl = useMemo<DeclarativeScreenController>(
    () =>
      createDeclarativeScreenController({
        screenId,
        invoke: (op, params, opts) => depsRef.current.ctx.store.bridge.invoke(op, params, opts),
        subscribeChanges: (topics, fn) => depsRef.current.ctx.store.subscribeChanges(topics, fn),
        getInitialTopics: () =>
          depsRef.current.getScreenTopics
            ? depsRef.current.getScreenTopics(depsRef.current.screenId)
            : depsRef.current.initialTopics,
        onOpenScreen: (s, p) => depsRef.current.ctx.openScreen(s, p),
        onOpenChat: (opts) => depsRef.current.ctx.openChat(opts),
        onToast: (msg) => depsRef.current.ctx.toast(msg),
        onCopy: (text, toast) => {
          void Clipboard.setStringAsync(text).then(
            () => depsRef.current.ctx.toast(toast ?? "Copied"),
            () => depsRef.current.ctx.toast("Could not copy to clipboard."),
          );
        },
        onOpenUrl: (url) => {
          void Linking.openURL(url).catch(() => depsRef.current.ctx.toast("Could not open link."));
        },
        onConfirmAction: (act, confirm) => {
          Alert.alert(act.confirm!.title, act.confirm!.body ?? "", [
            { text: "Cancel", style: "cancel" },
            {
              text: act.confirm!.confirm_label ?? "Confirm",
              style: act.confirm!.tone === "danger" ? "destructive" : "default",
              onPress: confirm,
            },
          ]);
        },
        surfaceSheetNotice: true,
      }),
    [screenId],
  );

  const state = useSyncExternalStore(ctrl.subscribe, ctrl.getSnapshot);

  useEffect(() => {
    ctrl.start(routeParams);
    return () => ctrl.stop();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [ctrl]);

  useEffect(() => {
    ctrl.setRouteParams(routeParams);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [ctrl, routeParamsKey]);

  if (state.loading && !state.reply) {
    return (
      <View style={{ flex: 1, padding: 24, justifyContent: "center", alignItems: "center", backgroundColor: c.stage }}>
        <T variant="meta" tone="ink3">
          Loading…
        </T>
      </View>
    );
  }

  if (state.error && !state.reply) {
    return (
      <View style={{ flex: 1, padding: 20, gap: 12, backgroundColor: c.stage }}>
        <View style={{ padding: 14, borderRadius: radius.block, backgroundColor: c.youSoft, borderWidth: 1, borderColor: c.you, gap: 6 }}>
          <T variant="label" tone="youInk">
            Could not load screen
          </T>
          <T variant="body" tone="youInk">
            {state.error}
          </T>
        </View>
        <Button label="Retry" kind="quiet" onPress={() => void ctrl.refresh()} />
      </View>
    );
  }

  if (!state.reply) return null;

  const { tree } = state.reply;
  const rootCounts = countSiblingIds(tree.children);
  const handlers: MobileRenderContext = {
    screenId,
    ctx,
    busy: state.actionBusy,
    rendering: state.rendering,
    queryMismatch: state.queryMismatch,
    onAction: (act, ownerPath, idx) => ctrl.triggerAction(act, ownerPath, idx),
    onSearchServer: (paramName, query) => ctrl.setSearchQuery(paramName, query),
    onLoadMore: (listKey, cursor) => void ctrl.loadMore(listKey, cursor),
    loadingMoreKey: state.loadingMoreKey,
    paginationByList: state.paginationByList,
    onFormSuccess: (ev) => ctrl.handleFormSuccess(ev),
    onReloadForm: (formPath, formId) => ctrl.reloadFormAt(formPath, formId),
    onFeedback: (msg, inst) => ctrl.showFeedback(msg, inst),
    onClearSheetNotice: (inst) => ctrl.clearSheetNotice(inst),
  };

  return (
    <View style={{ flex: 1, backgroundColor: c.stage }}>
      <ScrollView
        contentContainerStyle={{ padding: 16, paddingBottom: 32, gap: 14 }}
        refreshControl={
          <RefreshControl
            refreshing={state.refreshing}
            onRefresh={() => void ctrl.refresh({ manual: true })}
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
                <ActionButton key={i} action={a} busy={state.actionBusy} onPress={() => ctrl.triggerAction(a, "root", i)} />
              ))}
            </View>
          ) : null}
        </View>
        {state.error ? (
          <View style={{ padding: 12, borderRadius: radius.block, backgroundColor: c.youSoft, borderWidth: 1, borderColor: c.you }}>
            <T variant="ui" tone="youInk">
              {state.error}
            </T>
          </View>
        ) : null}
        {tree.children.map((child, idx) => {
          const seg = nodePathSegment(child, idx, rootCounts);
          return <MobileRenderNode key={seg} node={child} nodePath={`root/${seg}`} handlers={handlers} />;
        })}
      </ScrollView>

      <Sheet
        visible={state.activeSheet !== null}
        onClose={() => ctrl.closeSheet()}
        title={state.activeSheet?.sheet.title ?? state.activeSheet?.sheet.label}
      >
        {state.activeSheet ? (
          <View key={state.activeSheet.instance} style={{ padding: 16, gap: 12 }}>
            {state.sheetNotice ? (
              <View style={{ padding: 10, borderRadius: radius.block, backgroundColor: c.youSoft, borderWidth: 1, borderColor: c.you }}>
                <T variant="ui" tone="youInk">
                  {state.sheetNotice}
                </T>
              </View>
            ) : null}
            <MobileRenderNode
              node={state.activeSheet.sheet.content}
              nodePath={sheetContentPath(state.activeSheet.key)}
              handlers={{
                ...handlers,
                sheetInstance: state.activeSheet.instance,
                onCloseSheet: (inst) => ctrl.closeSheet(inst),
              }}
            />
          </View>
        ) : null}
      </Sheet>
    </View>
  );
}
