// The aside: a side question about the thread, answered by one call. The
// transcript does not change.

import { useState } from "react";
import { View } from "react-native";
import { useAppState, useStore } from "../lib/store";
import { Button, Field, Sheet, T } from "./ui";
import { Markdown } from "./Markdown";

export function AsideSheet({ visible, onClose, session }: { visible: boolean; onClose: () => void; session: string }) {
  const store = useStore();
  const state = useAppState();
  const [question, setQuestion] = useState("");
  const [asked, setAsked] = useState<string | null>(null);
  const ask = () => {
    if (!question.trim()) return;
    setAsked(question.trim());
    setQuestion("");
    void store.aside(session, question.trim());
  };
  return (
    <Sheet visible={visible} onClose={onClose} title="Aside" ground="stage" scroll={false}>
      <View style={{ flex: 1, paddingHorizontal: 16, gap: 12 }}>
        <T variant="ui" tone="ink2">
          Ask a side question about this thread. The answer comes from one call, and the thread does not change.
        </T>
        {asked ? (
          <T variant="label" tone="ink3">
            {asked}
          </T>
        ) : null}
        {asked && state.asideAnswer ? <Markdown text={state.asideAnswer} /> : asked ? <T variant="meta" tone="ink3">Asking…</T> : null}
      </View>
      <View style={{ flexDirection: "row", gap: 8, padding: 12 }}>
        <Field value={question} onChangeText={setQuestion} placeholder="Ask a side question" style={{ flex: 1 }} onSubmitEditing={ask} returnKeyType="send" accessibilityLabel="Side question" />
        <Button label="Ask" kind="ink" disabled={!question.trim()} onPress={ask} />
      </View>
    </Sheet>
  );
}
