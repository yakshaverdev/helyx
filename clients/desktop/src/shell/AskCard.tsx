import { useEffect, useRef, useState, type KeyboardEvent, type ReactNode } from "react";
import type { Ask, FormQuestion } from "../lib/types";
import { Icon } from "./icons";
import { Dot } from "./ui";

interface AskCardProps {
  ask: Ask;
  /** `answer` null denies an approval, or cancels a form or a secret. */
  onAnswer: (answer: unknown | null) => void;
}

/** An open ask is your move. Forms and secrets take focus only when the user is not typing; approvals never steal focus. */
export function AskCard({ ask, onAnswer }: AskCardProps) {
  const card = useRef<HTMLElement>(null);
  const kind = ask.request.kind;
  useEffect(() => {
    if (kind !== "form" && kind !== "secret") return;
    const active = document.activeElement;
    if (
      active instanceof HTMLInputElement ||
      active instanceof HTMLTextAreaElement ||
      (active instanceof HTMLElement && active.isContentEditable)
    ) {
      return;
    }
    card.current?.querySelector<HTMLElement>("[data-autofocus]")?.focus();
  }, [ask.ask_id, kind]);

  const request = ask.request;
  return (
    <section className="ask fresh" ref={card} aria-label="The agent asks">
      <div className="ask-top">
        <span className="move you"><Dot />Your move</span>
      </div>
      {request.kind === "form" ? (
        <Form questions={request.questions} title={request.text} onAnswer={onAnswer} />
      ) : request.kind === "secret" ? (
        <Secret label={request.label} hint={request.hint} onAnswer={onAnswer} />
      ) : (
        <Approval ask={ask} onAnswer={onAnswer} />
      )}
    </section>
  );
}

/** Escape refuses; Enter gives the primary answer. Both stay inside the card. */
function keysOf(onEnter: (e: KeyboardEvent) => void, onEscape: () => void) {
  return (e: KeyboardEvent) => {
    if (e.key === "Escape") {
      e.preventDefault();
      e.stopPropagation();
      onEscape();
    } else if (e.key === "Enter" && !e.nativeEvent.isComposing) {
      onEnter(e);
    }
  };
}

function Actions({ children }: { children: ReactNode }) {
  return <div className="ask-acts">{children}</div>;
}

function Approval({ ask, onAnswer }: AskCardProps) {
  const r = ask.request;
  const tool = r.kind === "approval" ? r.tool : ask.tool;
  const subject = r.kind === "approval" ? r.arguments : JSON.stringify(r, null, 2);
  const onKeyDown = (e: KeyboardEvent) => {
    if (e.key === "Escape") {
      e.preventDefault();
      e.stopPropagation();
      onAnswer(null);
    }
  };
  return (
    <div onKeyDown={onKeyDown}>
      <h3>Run <span className="mono">{tool}</span>?</h3>
      <pre>{subject}</pre>
      {r.text && <p>{r.text}</p>}
      <Actions>
        <button type="button" className="btn you" onClick={() => onAnswer({ decision: "allow" })}>
          Approve
        </button>
        <button type="button" className="btn quiet" onClick={() => onAnswer({ decision: "allow_session" })}>
          Always allow <span className="mono">{tool}</span> in this session
        </button>
        <button type="button" className="btn ghost" onClick={() => onAnswer(null)}>
          Deny <kbd>esc</kbd>
        </button>
      </Actions>
    </div>
  );
}

function Form({ questions, title, onAnswer }: { questions: FormQuestion[]; title: string; onAnswer: (a: unknown | null) => void }) {
  const [step, setStep] = useState(0);
  const [picked, setPicked] = useState<string[][]>(() => questions.map(() => []));
  const [other, setOther] = useState<string[]>(() => questions.map(() => ""));
  const q = questions[step];
  const last = step === questions.length - 1;
  const answered = picked[step].length > 0 || other[step].trim() !== "";

  const toggle = (label: string) =>
    setPicked((all) => all.map((p, i) => (i !== step ? p : q.multi_select ? (p.includes(label) ? p.filter((l) => l !== label) : [...p, label]) : [label])));
  const next = () =>
    last
      ? onAnswer({ answers: questions.map((qq, i) => ({ question: qq.question, selected: picked[i], other: other[i].trim() || null })) })
      : setStep(step + 1);

  const onKeyDown = keysOf((e) => {
    if (!answered || e.target instanceof HTMLButtonElement) return;
    e.preventDefault();
    e.stopPropagation();
    next();
  }, () => onAnswer(null));

  return (
    <div onKeyDown={onKeyDown}>
      <h3>{q.question}</h3>
      {(title || questions.length > 1 || q.multi_select) && (
        <p>
          {title && (/[.?!]$/.test(title) ? title : `${title}.`)}
          {questions.length > 1 && <span className="num"> Question {step + 1} of {questions.length}.</span>}
          {q.multi_select && " Choose one or more."}
        </p>
      )}
      <div className="opts" role={q.multi_select ? "group" : "radiogroup"}>
        {q.options.map((o, i) => {
          const on = picked[step].includes(o.label);
          return (
            <button key={o.label} type="button" role={q.multi_select ? "checkbox" : "radio"} aria-checked={on} className="opt" data-autofocus={i === 0 ? "1" : undefined} onClick={() => toggle(o.label)}>
              <span className={q.multi_select ? "rb sq" : "rb"} />
              <span>
                {o.label}
                {o.description && <small>{o.description}</small>}
              </span>
            </button>
          );
        })}
      </div>
      <label className="field">
        <input placeholder="Another answer" aria-label="Another answer" value={other[step]} onChange={(e) => setOther((all) => all.map((v, i) => (i === step ? e.target.value : v)))} />
      </label>
      <Actions>
        <button type="button" className="btn you" disabled={!answered} onClick={next}>
          {last ? "Answer" : "Next"} <kbd>⏎</kbd>
        </button>
        {step > 0 && <button type="button" className="btn quiet" onClick={() => setStep(step - 1)}>Back</button>}
        <button type="button" className="btn ghost" onClick={() => onAnswer(null)}>
          Skip <kbd>esc</kbd>
        </button>
      </Actions>
    </div>
  );
}

function Secret({ label, hint, onAnswer }: { label: string; hint?: string; onAnswer: (a: unknown | null) => void }) {
  const [value, setValue] = useState("");
  const [shown, setShown] = useState(false);
  const onKeyDown = keysOf((e) => {
    if (!value || e.target instanceof HTMLButtonElement) return;
    e.preventDefault();
    e.stopPropagation();
    onAnswer({ value });
  }, () => onAnswer(null));
  return (
    <div onKeyDown={onKeyDown}>
      <h3>Enter <span className="mono">{label}</span></h3>
      {hint && <p>{hint}</p>}
      <label className="field">
        <Icon name="key" />
        <input type={shown ? "text" : "password"} data-autofocus="1" autoComplete="off" spellCheck={false} aria-label={label} placeholder="Paste the value" value={value} onChange={(e) => setValue(e.target.value)} />
        <button type="button" className="ib sm" aria-label={shown ? "Hide the value" : "Show the value"} aria-pressed={shown} onClick={() => setShown((s) => !s)}>
          <Icon name="eye" />
        </button>
      </label>
      <Actions>
        <button type="button" className="btn you" disabled={!value} onClick={() => onAnswer({ value })}>
          Save secret <kbd>⏎</kbd>
        </button>
        <button type="button" className="btn ghost" onClick={() => onAnswer(null)}>
          Skip <kbd>esc</kbd>
        </button>
      </Actions>
    </div>
  );
}
