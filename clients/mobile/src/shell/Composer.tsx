// The composer: a floating surface (`float`, 1 pt `line`, 12 pt radius) with
// a text area of 1 to 6 lines, the Model and Effort chips, the context meter,
// the mic, and Send. With focus the edge is marigold (your move). While a turn
// runs and the field has no focus, the edge is ultramarine and an empty Send
// is Stop. A long press on Send while a turn runs queues a follow-up.

import { useMemo, useState } from "react";
import { Pressable, ScrollView, TextInput, View } from "react-native";
import { applySlashCommand, filterSlashCommands, slashQuery, type SlashCommand } from "../../../shared/commands";
import { formatDuration } from "../lib/attention";
import { haptic } from "../lib/haptics";
import { splitRef } from "../lib/models";
import { useStore } from "../lib/store";
import { useVoice } from "../lib/voice";
import { useTheme } from "../theme/ThemeProvider";
import { radius, TOUCH, type as typeRoles } from "../theme/tokens";
import { Icon } from "./Icon";
import { ProviderIcon } from "./ProviderIcon";
import { Chip, Menu, T } from "./ui";

const LINE = typeRoles.body.lineHeight;

export interface ComposerProps {
  session: string;
  draft: string;
  running: boolean;
  /** An ask is open: the composer is one line, with no chips and no meter. */
  askOpen: boolean;
  modelName: string | null;
  modelRef: string | null;
  effort: string | null;
  hasEfforts: boolean;
  /** The share of the context window in use, 0 to 100, when known. */
  contextPercent: number | null;
  onOpenModel: () => void;
  /** A voice transcript of this composer is on its way. */
  dictating: boolean;
  /** Slash commands and skills available for `/` autocomplete. */
  commands?: SlashCommand[];
}

export function Composer(props: ComposerProps) {
  const { c, composerShadow } = useTheme();
  const store = useStore();
  const voice = useVoice();
  const [focus, setFocus] = useState(false);
  const [height, setHeight] = useState<number>(LINE);
  const [queueMenu, setQueueMenu] = useState(false);
  const { session, draft, running, askOpen } = props;
  const hasText = draft.trim().length > 0;
  const dictating = props.dictating;
  const query = askOpen ? null : slashQuery(draft);
  const slashMatches = useMemo(
    () => (query !== null ? filterSlashCommands(props.commands ?? [], query) : []),
    [query, props.commands],
  );

  const edge = focus ? c.youLine : running ? c.agentLine : c.line;
  const placeholder = askOpen ? "Tell Helyx what to do instead" : running ? "Steer this turn, or queue a follow-up" : "Tell Helyx what to do";

  const stopVoice = async (thenSend: boolean) => {
    const audio = await voice.stop().catch(() => null);
    if (audio) void store.transcribe(session, audio.base64, audio.mime, thenSend);
  };

  const onSend = () => {
    if (voice.recording) {
      haptic.light();
      void stopVoice(true);
      return;
    }
    if (!hasText && running) {
      haptic.rigid();
      void store.abort(session);
      return;
    }
    if (!hasText) return;
    haptic.light();
    void store.send(session, draft, false);
  };

  const onMic = async () => {
    if (voice.recording) await stopVoice(false);
    else await voice.start().catch(() => false);
  };

  const stopMode = running && !hasText && !voice.recording;
  const sendFill = stopMode ? c.agent : hasText || voice.recording ? c.ink : c.hoverF;
  const sendInk = stopMode ? c.onAgent : hasText || voice.recording ? c.onInk : c.ink3;
  const provider = props.modelRef ? splitRef(props.modelRef).provider : "";

  return (
    <View style={[{ backgroundColor: c.float, borderRadius: radius.float, borderWidth: 1, borderColor: edge, marginHorizontal: 12, paddingTop: 8 }, composerShadow]}>
      {slashMatches.length > 0 ? (
        <ScrollView
          keyboardShouldPersistTaps="always"
          style={{ maxHeight: 180, borderBottomWidth: 1, borderBottomColor: c.rule, marginBottom: 4 }}
          accessibilityLabel="Slash commands"
        >
          {slashMatches.map((cmd) => (
            <Pressable
              key={cmd.name}
              accessibilityRole="button"
              accessibilityLabel={`Insert /${cmd.name}`}
              onPress={() => {
                haptic.light();
                store.setDraft(session, applySlashCommand(cmd));
              }}
              style={({ pressed }) => ({
                minHeight: TOUCH,
                paddingHorizontal: 14,
                paddingVertical: 8,
                flexDirection: "row",
                alignItems: "center",
                gap: 8,
                backgroundColor: pressed ? c.hoverF : "transparent",
              })}
            >
              <T variant="mono" style={{ fontSize: 13 }}>
                /{cmd.name}
              </T>
              {cmd.hint ? (
                <T variant="mono" tone="ink3" style={{ fontSize: 11.5 }}>
                  {cmd.hint}
                </T>
              ) : null}
              <T variant="meta" tone="ink3" numberOfLines={1} style={{ flex: 1 }}>
                {cmd.description}
              </T>
            </Pressable>
          ))}
        </ScrollView>
      ) : null}
      <TextInput
        value={draft}
        onChangeText={(t) => store.setDraft(session, t)}
        placeholder={dictating ? "Transcribing…" : placeholder}
        placeholderTextColor={c.ink3}
        selectionColor={c.you}
        cursorColor={c.you}
        multiline
        onFocus={() => setFocus(true)}
        onBlur={() => setFocus(false)}
        onContentSizeChange={(e) => setHeight(Math.min(LINE * 6, Math.max(LINE, e.nativeEvent.contentSize.height)))}
        accessibilityLabel="Message"
        style={[typeRoles.body, { color: c.ink, paddingHorizontal: 14, paddingTop: 4, paddingBottom: 4, height: height + 8, textAlignVertical: "top" }]}
      />
      <View style={{ flexDirection: "row", alignItems: "center", paddingHorizontal: 6, paddingBottom: 2 }}>
        {askOpen ? (
          <View style={{ flex: 1 }} />
        ) : (
          <View style={{ flex: 1, flexDirection: "row", alignItems: "center", flexWrap: "wrap" }}>
            <Chip label={props.modelName ?? "Model"} onPress={props.onOpenModel} leading={provider ? <ProviderIcon id={provider} /> : null} accessibilityLabel={`Model: ${props.modelName ?? "none"}`} />
            {props.hasEfforts ? <Chip label={props.effort ?? "Effort"} onPress={props.onOpenModel} accessibilityLabel={`Effort: ${props.effort ?? "default"}`} /> : null}
          </View>
        )}
        {!askOpen && (voice.recording || props.contextPercent !== null) ? (
          <T variant="meta" tone={voice.recording ? "ink" : "ink3"} style={{ marginRight: 2 }} accessibilityLabel={voice.recording ? "Recording time" : "Context used"}>
            {voice.recording ? formatDuration(voice.ms) : `${props.contextPercent}%`}
          </T>
        ) : null}
        <Pressable
          accessibilityRole="button"
          accessibilityLabel={voice.recording ? "Stop dictation" : "Dictate"}
          accessibilityState={{ selected: voice.recording }}
          onPress={() => void onMic()}
          style={{ width: TOUCH, height: TOUCH, alignItems: "center", justifyContent: "center" }}
        >
          <View style={{ width: 32, height: 32, borderRadius: radius.button, alignItems: "center", justifyContent: "center", backgroundColor: voice.recording ? c.selectedF : "transparent" }}>
            <Icon name="mic" color={c.ink2} />
          </View>
        </Pressable>
        <Pressable
          accessibilityRole="button"
          accessibilityLabel={stopMode ? "Stop the turn" : running ? "Steer" : "Send"}
          accessibilityState={{ disabled: !hasText && !running && !voice.recording }}
          onPress={onSend}
          onLongPress={() => {
            if (running && hasText) setQueueMenu(true);
          }}
          style={{ width: TOUCH, height: TOUCH, alignItems: "center", justifyContent: "center" }}
        >
          <View style={{ width: 32, height: 32, borderRadius: radius.button, backgroundColor: sendFill, alignItems: "center", justifyContent: "center" }}>
            <Icon name={stopMode ? "stop" : "arrowUp"} color={sendInk} />
          </View>
        </Pressable>
      </View>
      <Menu
        visible={queueMenu}
        onClose={() => setQueueMenu(false)}
        items={[
          { title: "Steer this turn", detail: "The agent reads it now.", onPress: () => void store.send(session, draft, false) },
          { title: "Queue as a follow-up", detail: "It goes after this turn ends.", onPress: () => void store.send(session, draft, true) },
        ]}
      />
    </View>
  );
}
