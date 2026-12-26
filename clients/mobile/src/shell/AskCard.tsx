// The ask card: an open ask is your move. The card floats above the
// composer: `float`, a 1 pt `you-line` border, the float shadow. The marigold
// button is the only marigold fill on the screen, 44 pt high, in reach of
// the thumb. A long form scrolls inside the card, at most half the screen.

import { useState } from "react";
import { Pressable, ScrollView, useWindowDimensions, View } from "react-native";
import { haptic } from "../lib/haptics";
import type { Ask, AskAnswer, FormQuestion } from "../lib/types";
import { useTheme } from "../theme/ThemeProvider";
import { radius, TOUCH } from "../theme/tokens";
import { Icon } from "./Icon";
import { YouDot } from "./Marks";
import { Button, Field, IconButton, T } from "./ui";

export function AskCard({ ask, onAnswer }: { ask: Ask; onAnswer: (answer: AskAnswer) => Promise<boolean> }) {
  const { c, floatShadow } = useTheme();
  const { height } = useWindowDimensions();
  const [busy, setBusy] = useState(false);
  const send = async (answer: AskAnswer, success: boolean) => {
    setBusy(true);
    if (success) haptic.success();
    else haptic.rigid();
    const ok = await onAnswer(answer);
    if (!ok) setBusy(false);
  };
  return (
    <View
      accessibilityLabel="Your move"
      style={[{ backgroundColor: c.float, borderRadius: radius.float, borderWidth: 1, borderColor: c.youLine, marginHorizontal: 12, marginBottom: 8, maxHeight: height * 0.5 }, floatShadow]}
    >
      <ScrollView contentContainerStyle={{ paddingHorizontal: 14, paddingTop: 12, paddingBottom: 12 }} keyboardShouldPersistTaps="handled">
        <View style={{ flexDirection: "row", alignItems: "center", gap: 8, marginBottom: 8 }}>
          <YouDot />
          <T variant="label" tone="youInk">
            Your move
          </T>
        </View>
        {ask.request.type === "approval" ? (
          <Approval ask={ask} busy={busy} send={send} />
        ) : ask.request.type === "form" ? (
          <Form questions={ask.request.questions} busy={busy} send={send} />
        ) : ask.request.type === "secret" ? (
          <Secret label={ask.request.label} hint={ask.request.hint} delivery={ask.request.delivery} busy={busy} send={send} />
        ) : (
          <T variant="body">{ask.request.text}</T>
        )}
      </ScrollView>
    </View>
  );
}

type Send = (answer: AskAnswer, success: boolean) => Promise<void>;

function readArguments(json: string): { command: string; reason: string | null } {
  try {
    const v = JSON.parse(json) as { [k: string]: unknown };
    const command = typeof v.command === "string" ? v.command : typeof v.path === "string" ? v.path : JSON.stringify(v, null, 2);
    const reason = typeof v.reason === "string" ? v.reason : typeof v.description === "string" ? v.description : null;
    return { command, reason };
  } catch {
    return { command: json, reason: null };
  }
}

function Approval({ ask, busy, send }: { ask: Ask; busy: boolean; send: Send }) {
  const { c } = useTheme();
  if (ask.request.type !== "approval") return null;
  const { command, reason } = readArguments(ask.request.arguments);
  const summary = ask.request.text.trim();
  return (
    <View style={{ gap: 10 }}>
      <T variant="title">{`Run ${ask.request.tool}?`}</T>
      {summary ? (
        <T variant="ui" tone="ink2">
          {summary}
        </T>
      ) : null}
      <ScrollView horizontal showsHorizontalScrollIndicator={false} style={{ backgroundColor: c.block, borderRadius: radius.block }} contentContainerStyle={{ padding: 10 }}>
        <T variant="code" selectable>
          {command}
        </T>
      </ScrollView>
      {reason && reason !== summary ? (
        <T variant="ui" tone="ink2">
          {reason}
        </T>
      ) : null}
      <Button label="Approve" kind="you" disabled={busy} onPress={() => void send({ type: "approval", allow: true }, true)} />
      <Button label="Deny" kind="ghost" disabled={busy} onPress={() => void send({ type: "approval", allow: false }, false)} />
    </View>
  );
}

function Form({ questions, busy, send }: { questions: FormQuestion[]; busy: boolean; send: Send }) {
  const { c } = useTheme();
  const [picked, setPicked] = useState<string[][]>(() => questions.map(() => []));
  const [other, setOther] = useState<(string | null)[]>(() => questions.map(() => null));
  const pick = (q: number, label: string, multi: boolean) =>
    setPicked((all) => all.map((p, i) => (i !== q ? p : multi ? (p.includes(label) ? p.filter((x) => x !== label) : [...p, label]) : [label])));
  const toggleOther = (q: number, multi: boolean) => {
    setOther((all) => all.map((o, i) => (i !== q ? o : o === null ? "" : null)));
    if (!multi) setPicked((all) => all.map((p, i) => (i === q ? [] : p)));
  };
  const ready = questions.every((_, i) => picked[i].length > 0 || (other[i] ?? "").trim().length > 0);
  return (
    <View style={{ gap: 12 }}>
      {questions.map((q, qi) => (
        <View key={qi} style={{ gap: 4 }}>
          <T variant="title">{q.question}</T>
          {q.options.map((o) => {
            const on = picked[qi].includes(o.label);
            return (
              <Pressable
                key={o.label}
                accessibilityRole={q.multiSelect ? "checkbox" : "radio"}
                accessibilityState={{ checked: on }}
                onPress={() => {
                  pick(qi, o.label, q.multiSelect);
                  if (!q.multiSelect && other[qi] !== null) setOther((all) => all.map((x, i) => (i === qi ? null : x)));
                }}
                style={({ pressed }) => ({ minHeight: TOUCH, flexDirection: "row", gap: 10, alignItems: "center", paddingVertical: 6, borderRadius: 8, backgroundColor: pressed ? c.hoverF : "transparent" })}
              >
                <Choice on={on} multi={q.multiSelect} />
                <View style={{ flex: 1 }}>
                  <T variant="ui">{o.label}</T>
                  {o.description ? (
                    <T variant="meta" tone="ink3">
                      {o.description}
                    </T>
                  ) : null}
                </View>
              </Pressable>
            );
          })}
          <Pressable accessibilityRole={q.multiSelect ? "checkbox" : "radio"} accessibilityState={{ checked: other[qi] !== null }} onPress={() => toggleOther(qi, q.multiSelect)} style={{ minHeight: TOUCH, flexDirection: "row", gap: 10, alignItems: "center" }}>
            <Choice on={other[qi] !== null} multi={q.multiSelect} />
            <T variant="ui">Other</T>
          </Pressable>
          {other[qi] !== null ? <Field autoFocus value={other[qi] ?? ""} onChangeText={(t) => setOther((all) => all.map((x, i) => (i === qi ? t : x)))} placeholder="Your answer" accessibilityLabel="Other answer" /> : null}
        </View>
      ))}
      <Button
        label="Answer"
        kind="you"
        disabled={busy || !ready}
        onPress={() => void send({ type: "form", items: questions.map((_, i) => ({ selected: picked[i], other: other[i]?.trim() ? other[i]!.trim() : null })) }, true)}
      />
      <Button label="Cancel" kind="ghost" disabled={busy} onPress={() => void send({ type: "cancel" }, false)} />
    </View>
  );
}

function Choice({ on, multi }: { on: boolean; multi: boolean }) {
  const { c } = useTheme();
  return (
    <View style={{ width: 20, height: 20, borderRadius: multi ? 5 : 10, borderWidth: 1.5, borderColor: on ? c.ink : c.line, alignItems: "center", justifyContent: "center", backgroundColor: on && multi ? c.ink : "transparent" }}>
      {on ? multi ? <Icon name="check" size={14} color={c.onInk} /> : <View style={{ width: 10, height: 10, borderRadius: 5, backgroundColor: c.ink }} /> : null}
    </View>
  );
}

function Secret({ label, hint, delivery, busy, send }: { label: string; hint: string | null; delivery: string; busy: boolean; send: Send }) {
  const [value, setValue] = useState("");
  const [shown, setShown] = useState(false);
  return (
    <View style={{ gap: 10 }}>
      <T variant="title">{label}</T>
      {hint ? (
        <T variant="ui" tone="ink2">
          {hint}
        </T>
      ) : null}
      <View style={{ flexDirection: "row", alignItems: "center", gap: 4 }}>
        <Field
          mono
          value={value}
          onChangeText={setValue}
          secureTextEntry={!shown}
          textContentType="password"
          autoComplete="off"
          autoCapitalize="none"
          autoCorrect={false}
          placeholder="Value"
          style={{ flex: 1 }}
          accessibilityLabel={label}
        />
        <IconButton name={shown ? "eyeOff" : "eye"} label={shown ? "Hide the value" : "Show the value"} onPress={() => setShown((v) => !v)} />
      </View>
      <T variant="meta" tone="ink3">
        {delivery === "file" ? "Delivered as a file, mode 0600" : "Delivered inline to the tool"}
      </T>
      <Button label="Submit" kind="you" disabled={busy || !value} onPress={() => void send({ type: "secret", value }, true)} />
      <Button label="Cancel" kind="ghost" disabled={busy} onPress={() => void send({ type: "cancel" }, false)} />
    </View>
  );
}
