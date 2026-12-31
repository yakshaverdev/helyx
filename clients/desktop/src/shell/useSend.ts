// What the composer sends: a prompt, a steer or a follow-up of a running
// turn, the first prompt of a new thread, and the `/btw` and `/handoff`
// commands with the cards that show their answers. A send that fails puts
// the draft back.

import { useEffect, useRef, useState } from "react";
import type { Bridge } from "../lib/bridge";
import { composeMessage } from "../lib/cites";
import { parseComposerCommand } from "../lib/commands";
import type { ModelEntry } from "../lib/models";
import type { DesktopState } from "../lib/types";
import { applyStrip, type Registry } from "./regions";
import type { Drafts } from "./useDrafts";

interface Input {
  bridge: Bridge;
  registry: Registry;
  state: DesktopState;
  pref: <T>(key: string) => T;
  selected: string | null;
  setSelected: (session: string) => void;
  running: boolean;
  model: ModelEntry | null;
  effort: string | null;
  stripValues: Record<string, string>;
  drafts: Drafts;
  toast: (message: string) => void;
  fail: (e: unknown) => void;
}

export function useSend({ bridge, registry, state, pref, selected, setSelected, running, model, effort, stripValues, drafts, toast, fail }: Input) {
  const [sideChat, setSideChat] = useState<{ session: string; question: string; answer: string | null } | null>(null);
  const [handoff, setHandoff] = useState<{ prompt: string; source: string } | null>(null);
  const selectedRef = useRef(selected);
  selectedRef.current = selected;

  // The cards belong to the thread that asked.
  useEffect(() => {
    setSideChat(null);
    setHandoff(null);
  }, [selected, bridge]);

  const startThread = async (prompt: string, given?: { model: string; effort: string | null }): Promise<boolean> => {
    const use = given ?? (model ? { model: model.ref, effort } : null);
    if (!use) {
      toast("No model is ready. Add a provider in Settings.");
      return false;
    }
    // The project of the thread is a fact of the shell. A product adds what it needs to it.
    const request = applyStrip(registry, { state, values: stripValues, pref }, { prompt, model: use.model, effort: use.effort, project: stripValues.project || null });
    try {
      const { session } = await bridge.startSession(request);
      setSelected(session);
      return true;
    } catch (e) {
      fail(e);
      return false;
    }
  };

  const submit = (text: string, followUp: boolean) => {
    const command = parseComposerCommand(text);
    if (command.kind !== "message" && !selected) return toast(`Open a thread to use ${command.kind === "btw" ? "/btw" : "/handoff"}`);
    const key = drafts.key;
    const savedCites = drafts.cites;
    drafts.setDraft("");
    if (command.kind === "btw") {
      const origin = selected!;
      setSideChat({ session: origin, question: command.question, answer: null });
      bridge
        .sendMessage(origin, command.question, "aside")
        .then(
          (r) => {
            if (r.kind === "aside" && selectedRef.current === origin) {
              setSideChat({ session: origin, question: command.question, answer: r.answer });
            }
          },
          (e) => {
            if (selectedRef.current === origin) setSideChat(null);
            drafts.restore(key, text, savedCites);
            fail(e);
          },
        );
      return;
    }
    if (command.kind === "handoff") {
      const origin = selected!;
      bridge
        .sendMessage(origin, command.goal, "handoff")
        .then(
          (r) => {
            if (r.kind === "handoff" && selectedRef.current === origin) {
              setHandoff({ prompt: r.prompt, source: r.source_session });
            }
          },
          (e) => {
            drafts.restore(key, text, savedCites);
            fail(e);
          },
        );
      return;
    }
    const message = composeMessage(command.text, savedCites);
    drafts.clearCites(key);
    if (!selected) {
      void startThread(message).then((ok) => {
        if (!ok) drafts.restore(key, text, savedCites);
      });
      return;
    }
    bridge
      .sendMessage(selected, message, running ? (followUp ? "follow_up" : "steer") : "prompt")
      .catch((e) => {
        drafts.restore(key, text, savedCites);
        fail(e);
      });
  };

  const abort = () => selected && bridge.abortTurn(selected).catch(fail);

  /** Starts the thread of the handoff card with its prompt. */
  const startHandoff = () => {
    if (!handoff || !model) return;
    const prompt = handoff.prompt;
    setHandoff(null);
    void startThread(prompt, { model: model.ref, effort });
  };

  const activeSideChat = sideChat && sideChat.session === selected ? sideChat : null;
  const activeHandoff = handoff && handoff.source === selected ? handoff : null;

  return {
    submit,
    abort,
    sideChat: activeSideChat,
    closeSideChat: () => setSideChat(null),
    handoff: activeHandoff,
    closeHandoff: () => setHandoff(null),
    startHandoff,
  };
}
