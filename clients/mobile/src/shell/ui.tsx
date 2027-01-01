// The shared pieces of the shell: text in the type roles, buttons, chips,
// a segmented bar, a sheet, a menu, a field, and the toast. Each floating
// surface is opaque, with a 1 pt `line` border and the float shadow. A docked
// region has no border. Nothing has a blur.

import { useEffect, useRef, useState, type ReactNode } from "react";
import {
  Animated,
  Modal,
  Platform,
  Pressable,
  ScrollView,
  Text,
  TextInput,
  View,
  type StyleProp,
  type TextInputProps,
  type TextProps,
  type TextStyle,
  type ViewStyle,
} from "react-native";
import { useSafeAreaInsets } from "react-native-safe-area-context";
import { useTheme } from "../theme/ThemeProvider";
import { motion, radius, TOUCH, type as typeRoles } from "../theme/tokens";
import { Icon, type IconName } from "./Icon";
import type { Toast } from "../lib/store";

type Role = keyof typeof typeRoles;
type Tone = "ink" | "ink2" | "ink3" | "youInk" | "agent" | "onInk" | "onYou" | "onAgent" | "addInk" | "delInk";

export function T({ variant = "ui", tone = "ink", style, ...rest }: TextProps & { variant?: Role; tone?: Tone; style?: StyleProp<TextStyle> }) {
  const { c } = useTheme();
  return <Text {...rest} style={[typeRoles[variant] as TextStyle, { color: c[tone] }, style]} />;
}

type ButtonKind = "ink" | "you" | "quiet" | "ghost" | "agent";

export function Button({
  label,
  kind = "quiet",
  onPress,
  disabled,
  icon,
  style,
  height = TOUCH,
  accessibilityLabel,
}: {
  label: string;
  kind?: ButtonKind;
  onPress: () => void;
  disabled?: boolean;
  icon?: IconName;
  style?: StyleProp<ViewStyle>;
  height?: number;
  accessibilityLabel?: string;
}) {
  const { c } = useTheme();
  const fill = { ink: c.ink, you: c.you, quiet: c.hoverF, ghost: "transparent", agent: c.agent }[kind];
  const ink = { ink: c.onInk, you: c.onYou, quiet: c.ink, ghost: c.ink, agent: c.onAgent }[kind];
  return (
    <Pressable
      accessibilityRole="button"
      accessibilityLabel={accessibilityLabel ?? label}
      accessibilityState={{ disabled: !!disabled }}
      disabled={disabled}
      onPress={onPress}
      style={({ pressed }) => [
        {
          height,
          minWidth: TOUCH,
          borderRadius: radius.button,
          backgroundColor: disabled && kind !== "ghost" ? c.hoverF : fill,
          paddingHorizontal: 16,
          flexDirection: "row",
          alignItems: "center",
          justifyContent: "center",
          gap: 6,
          opacity: pressed ? 0.82 : 1,
        },
        style,
      ]}
    >
      {icon ? <Icon name={icon} color={disabled ? c.ink3 : ink} /> : null}
      <Text style={[typeRoles.ui as TextStyle, { fontFamily: typeRoles.label.fontFamily, color: disabled ? c.ink3 : ink }]}>{label}</Text>
    </Pressable>
  );
}

/** A square icon button with a 44 pt touch area. */
export function IconButton({ name, onPress, label, color, size = 16, filled }: { name: IconName; onPress: () => void; label: string; color?: string; size?: number; filled?: boolean }) {
  return (
    <Pressable accessibilityRole="button" accessibilityLabel={label} onPress={onPress} hitSlop={4} style={({ pressed }) => ({ width: TOUCH, height: TOUCH, alignItems: "center", justifyContent: "center", opacity: pressed ? 0.6 : 1 })}>
      <Icon name={name} color={color} size={size} filled={filled} />
    </Pressable>
  );
}

/** A chip is text with a chevron: no outline, no fill at rest. */
export function Chip({ label, onPress, leading, accessibilityLabel }: { label: string; onPress: () => void; leading?: ReactNode; accessibilityLabel?: string }) {
  const { c } = useTheme();
  return (
    <Pressable
      accessibilityRole="button"
      accessibilityLabel={accessibilityLabel ?? label}
      onPress={onPress}
      style={({ pressed }) => ({ minHeight: TOUCH, paddingHorizontal: 6, flexDirection: "row", alignItems: "center", gap: 5, borderRadius: 7, backgroundColor: pressed ? c.hoverF : "transparent" })}
    >
      {leading}
      <T variant="label" numberOfLines={1} style={{ maxWidth: 150 }}>
        {label}
      </T>
      <Icon name="chevronDown" size={12} color={c.ink3} />
    </Pressable>
  );
}

export function Segmented<V extends string>({ value, options, onChange }: { value: V; options: { value: V; label: string }[]; onChange: (v: V) => void }) {
  const { c } = useTheme();
  return (
    <View style={{ flexDirection: "row", backgroundColor: c.hover, borderRadius: radius.button, padding: 3 }} accessibilityRole="tablist">
      {options.map((o) => {
        const on = o.value === value;
        return (
          <Pressable
            key={o.value}
            accessibilityRole="tab"
            accessibilityState={{ selected: on }}
            onPress={() => onChange(o.value)}
            style={{ flex: 1, minHeight: 36, borderRadius: 8, alignItems: "center", justifyContent: "center", backgroundColor: on ? c.float : "transparent" }}
          >
            <T variant="label" tone={on ? "ink" : "ink2"}>
              {o.label}
            </T>
          </Pressable>
        );
      })}
    </View>
  );
}

/** A text field: 16 pt or more, a marigold cursor and focus edge. */
export function Field({ mono, style, ...props }: TextInputProps & { mono?: boolean }) {
  const { c } = useTheme();
  const [focus, setFocus] = useState(false);
  return (
    <TextInput
      placeholderTextColor={c.ink3}
      selectionColor={c.you}
      cursorColor={c.you}
      {...props}
      onFocus={(e) => {
        setFocus(true);
        props.onFocus?.(e);
      }}
      onBlur={(e) => {
        setFocus(false);
        props.onBlur?.(e);
      }}
      style={[
        typeRoles.body as TextStyle,
        mono ? { fontFamily: typeRoles.code.fontFamily, fontSize: 16 } : null,
        { color: c.ink, minHeight: TOUCH, borderRadius: radius.field, backgroundColor: c.hover, paddingHorizontal: 12, paddingVertical: 10, borderWidth: 1, borderColor: focus ? c.youLine : "transparent" },
        style,
      ]}
    />
  );
}

export function Rule() {
  const { c } = useTheme();
  return <View style={{ height: 1, backgroundColor: c.rule }} />;
}

/** A section label: sentence case, weight 500, never uppercase tracking. */
export function SectionLabel({ children, tone = "ink3", right }: { children: ReactNode; tone?: Tone; right?: ReactNode }) {
  return (
    <View style={{ flexDirection: "row", alignItems: "center", justifyContent: "space-between", paddingHorizontal: 16, paddingTop: 16, paddingBottom: 6 }}>
      <T variant="label" tone={tone}>
        {children}
      </T>
      {right}
    </View>
  );
}

/**
 * A sheet of the system: the page sheet on iOS, with its drag to close, and
 * a slide on Android. Its ground is an opaque token.
 */
export function Sheet({
  visible,
  onClose,
  onDismiss,
  title,
  ground = "stage",
  children,
  right,
  scroll = true,
}: {
  visible: boolean;
  onClose: () => void;
  onDismiss?: () => void;
  title?: ReactNode;
  ground?: "stage" | "shell" | "float";
  children: ReactNode;
  right?: ReactNode;
  scroll?: boolean;
}) {
  const { c } = useTheme();
  const insets = useSafeAreaInsets();
  const wasVisible = useRef(visible);
  useEffect(() => {
    if (Platform.OS !== "ios" && wasVisible.current && !visible) {
      onDismiss?.();
    }
    wasVisible.current = visible;
  }, [visible, onDismiss]);
  const body = scroll ? (
    <ScrollView keyboardShouldPersistTaps="handled" contentContainerStyle={{ paddingBottom: insets.bottom + 24 }}>
      {children}
    </ScrollView>
  ) : (
    <View style={{ flex: 1, paddingBottom: insets.bottom }}>{children}</View>
  );
  return (
    <Modal
      visible={visible}
      onRequestClose={onClose}
      onDismiss={Platform.OS === "ios" ? onDismiss : undefined}
      animationType="slide"
      presentationStyle={Platform.OS === "ios" ? "pageSheet" : "fullScreen"}
    >
      <View style={{ flex: 1, backgroundColor: c[ground], paddingTop: Platform.OS === "ios" ? 0 : insets.top }}>
        <View style={{ alignItems: "center", paddingTop: 6 }}>
          <View style={{ width: 36, height: 5, borderRadius: 3, backgroundColor: c.line }} />
        </View>
        {title !== undefined ? (
          <View style={{ flexDirection: "row", alignItems: "center", paddingLeft: 16, paddingRight: 4, minHeight: 52 }}>
            {typeof title === "string" ? (
              <T variant="title" style={{ flex: 1 }} accessibilityRole="header">
                {title}
              </T>
            ) : (
              <View style={{ flex: 1 }}>{title}</View>
            )}
            {right}
            <IconButton name="close" label="Close" onPress={onClose} />
          </View>
        ) : null}
        {body}
      </View>
    </Modal>
  );
}

export interface MenuItem {
  title: string;
  detail?: string;
  onPress: () => void;
  destructive?: boolean;
}

/** A menu: a floating card of 44 pt rows near the thumb, over a dimmed ground. */
export function Menu({ visible, onClose, items, title }: { visible: boolean; onClose: () => void; items: MenuItem[]; title?: string }) {
  const { c, floatShadow } = useTheme();
  const insets = useSafeAreaInsets();
  return (
    <Modal visible={visible} transparent animationType="fade" onRequestClose={onClose}>
      <Pressable accessibilityLabel="Close the menu" onPress={onClose} style={{ flex: 1, backgroundColor: "rgba(0,0,0,0.28)", justifyContent: "flex-end", padding: 12, paddingBottom: insets.bottom + 12 }}>
        <View style={[{ backgroundColor: c.float, borderRadius: radius.float, borderWidth: 1, borderColor: c.line, paddingVertical: 4 }, floatShadow]}>
          {title ? (
            <View style={{ paddingHorizontal: 16, paddingVertical: 10 }}>
              <T variant="label" tone="ink3">
                {title}
              </T>
            </View>
          ) : null}
          {items.map((item, i) => (
            <View key={item.title}>
              {i > 0 || title ? <Rule /> : null}
              <Pressable
                accessibilityRole="menuitem"
                onPress={() => {
                  onClose();
                  item.onPress();
                }}
                style={({ pressed }) => ({ minHeight: TOUCH, paddingHorizontal: 16, paddingVertical: 10, justifyContent: "center", backgroundColor: pressed ? c.hoverF : "transparent" })}
              >
                <T variant="ui" tone={item.destructive ? "delInk" : "ink"}>
                  {item.title}
                </T>
                {item.detail ? (
                  <T variant="meta" tone="ink3" style={{ marginTop: 2 }}>
                    {item.detail}
                  </T>
                ) : null}
              </Pressable>
            </View>
          ))}
        </View>
      </Pressable>
    </Modal>
  );
}

/** The toast: a floating surface above the foot. Undo shows a countdown in tabular figures. */
export function ToastView({
  toast,
  onUndo,
  onAction,
  onDismiss,
  bottom,
}: {
  toast: Toast | null;
  onUndo: () => void;
  onAction?: (toast: Toast) => void;
  onDismiss: () => void;
  bottom: number;
}) {
  const { c, floatShadow } = useTheme();
  const fade = useRef(new Animated.Value(0)).current;
  const [left, setLeft] = useState(5);
  useEffect(() => {
    if (!toast) return;
    fade.setValue(0);
    Animated.timing(fade, { toValue: 1, duration: motion.toast, useNativeDriver: true }).start();
    setLeft(5);
    if (!toast.undo) return;
    const timer = setInterval(() => setLeft((s) => Math.max(0, s - 1)), 1000);
    return () => clearInterval(timer);
  }, [toast, fade]);
  if (!toast) return null;
  return (
    <Animated.View
      accessibilityLiveRegion="polite"
      style={[
        { position: "absolute", left: 12, right: 12, bottom, opacity: fade, transform: [{ translateY: fade.interpolate({ inputRange: [0, 1], outputRange: [4, 0] }) }] },
        { backgroundColor: c.float, borderRadius: radius.float, borderWidth: 1, borderColor: c.line, flexDirection: "row", alignItems: "center", paddingLeft: 16, minHeight: 48 },
        floatShadow,
      ]}
    >
      <Pressable style={{ flex: 1, paddingVertical: 12 }} onPress={onDismiss} accessibilityRole="button" accessibilityLabel={`${toast.text}. Dismiss`}>
        <T variant="ui">{toast.text}</T>
      </Pressable>
      {toast.undo ? (
        <Pressable accessibilityRole="button" accessibilityLabel="Undo" onPress={onUndo} style={{ minHeight: TOUCH, paddingHorizontal: 16, flexDirection: "row", alignItems: "center", gap: 8 }}>
          <T variant="label">Undo</T>
          <T variant="meta" tone="ink3">
            {left}
          </T>
        </Pressable>
      ) : toast.action ? (
        <Pressable
          accessibilityRole="button"
          accessibilityLabel={toast.action.label}
          onPress={() => onAction?.(toast)}
          style={{ minHeight: TOUCH, paddingHorizontal: 16, flexDirection: "row", alignItems: "center" }}
        >
          <T variant="label">{toast.action.label}</T>
        </Pressable>
      ) : null}
    </Animated.View>
  );
}
