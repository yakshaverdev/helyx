import { useEffect, useRef, useState, type KeyboardEvent } from "react";
import { FileLock2, KeyRound, ShieldQuestion, MessageSquareMore, Eye, EyeOff } from "lucide-react";
import type { Ask, FormQuestion } from "../lib/types";
import { Kbd } from "./ui";

interface AskCardProps {
  ask: Ask;
  /** `answer` null denies or cancels. */
  onAnswer: (answer: unknown | null) => void;
}

/** The focused card of an open ask, mounted over the composer. */
export function AskCard({ ask, onAnswer }: AskCardProps) {
  const card = useRef<HTMLDivElement>(null);
  useEffect(() => {
    const first = card.current?.querySelector<HTMLElement>("input, [data-autofocus]");
    (first ?? card.current)?.focus();
  }, [ask.ask_id]);

  const request = ask.request;
  return (
    <div className="ask-card" ref={card} tabIndex={-1} role="dialog" aria-label="The agent asks">
      {request.kind === "approval" ? (
        <Approval ask={ask} onAnswer={onAnswer} />
      ) : request.kind === "form" ? (
        <Form questions={request.questions} title={request.text} onAnswer={onAnswer} />
      ) : request.kind === "secret" ? (
        <Secret label={request.label} hint={request.hint} delivery={request.delivery} onAnswer={onAnswer} />
      ) : (
        <Approval ask={ask} onAnswer={onAnswer} />
      )}
    </div>
  );
}

function Approval({ ask, onAnswer }: AskCardProps) {
  const r = ask.request;
  const args = r.kind === "approval" ? r.arguments : JSON.stringify(r, null, 2);
  const onKey = (e: KeyboardEvent) => {
    if (e.key === "Enter") {
      e.preventDefault();
      e.stopPropagation();
      onAnswer({ decision: e.altKey ? "allow_session" : "allow" });
    } else if (e.key === "Escape") {
      e.preventDefault();
      e.stopPropagation();
      onAnswer(null);
    }
  };
  return (
    <div onKeyDown={onKey} data-autofocus tabIndex={0} className="ask-inner">
      <div className="ask-head tone-waiting">
        <ShieldQuestion size={15} aria-hidden />
        <span className="ask-title">Allow <span className="mono">{r.kind === "approval" ? r.tool : ask.tool}</span>?</span>
        {r.kind === "approval" && r.provider && <span className="badge">{r.provider}</span>}
      </div>
      {r.text && <p className="ask-text">{r.text}</p>}
      <pre className="ask-args mono">{args}</pre>
      <div className="ask-actions">
        <button type="button" className="ghost-btn" onClick={() => onAnswer(null)}>Deny <Kbd>Esc</Kbd></button>
        <button type="button" className="ghost-btn" onClick={() => onAnswer({ decision: "allow_session" })}>Allow for session <Kbd>⌥↵</Kbd></button>
        <button type="button" className="primary-btn" onClick={() => onAnswer({ decision: "allow" })}>Allow <Kbd>↵</Kbd></button>
      </div>
    </div>
  );
}

function Form({ questions, title, onAnswer }: { questions: FormQuestion[]; title: string; onAnswer: (a: unknown | null) => void }) {
  const [step, setStep] = useState(0);
  const [picked, setPicked] = useState<string[][]>(() => questions.map(() => []));
  const [other, setOther] = useState<string[]>(() => questions.map(() => ""));
  const q = questions[step];
  const last = step === questions.length - 1;
  const answered = (i: number) => picked[i].length > 0 || other[i].trim() !== "";

  const toggle = (label: string) =>
    setPicked((all) =>
      all.map((p, i) => (i !== step ? p : q.multi_select ? (p.includes(label) ? p.filter((l) => l !== label) : [...p, label]) : [label])),
    );

  const finish = () =>
    onAnswer({
      answers: questions.map((qq, i) => ({ question: qq.question, selected: picked[i], other: other[i].trim() || null })),
    });

  const next = () => (last ? finish() : setStep(step + 1));

  const onKey = (e: KeyboardEvent) => {
    if (e.key === "Escape") {
      e.preventDefault();
      e.stopPropagation();
      onAnswer(null);
    } else if (e.key === "Enter" && answered(step) && !(e.target instanceof HTMLButtonElement)) {
      e.preventDefault();
      e.stopPropagation();
      next();
    } else if (/^[1-4]$/.test(e.key) && !(e.target instanceof HTMLInputElement)) {
      const opt = q.options[Number(e.key) - 1];
      if (opt) toggle(opt.label);
    }
  };

  return (
    <div onKeyDown={onKey} className="ask-inner" data-autofocus tabIndex={0}>
      <div className="ask-head">
        <MessageSquareMore size={15} aria-hidden />
        <span className="ask-title">{title || "A question"}</span>
        {questions.length > 1 && (
          <span className="steps" role="tablist" aria-label="Questions">
            {questions.map((qq, i) => (
              <button key={i} type="button" role="tab" aria-selected={i === step} className={`step ${i === step ? "is-active" : ""} ${answered(i) ? "is-done" : ""}`} onClick={() => setStep(i)}>
                {qq.header}
              </button>
            ))}
          </span>
        )}
      </div>
      <p className="ask-text">{q.question}{q.multi_select && <span className="muted"> · choose any</span>}</p>
      <div className="options" role={q.multi_select ? "group" : "radiogroup"}>
        {q.options.map((o, i) => {
          const on = picked[step].includes(o.label);
          return (
            <button key={o.label} type="button" role={q.multi_select ? "checkbox" : "radio"} aria-checked={on} className={`option ${on ? "is-on" : ""}`} onClick={() => toggle(o.label)}>
              <span className="option-key mono">{i + 1}</span>
              <span className="option-text">
                <span>{o.label}</span>
                {o.description && <span className="muted">{o.description}</span>}
              </span>
            </button>
          );
        })}
        <input
          className="text-input"
          placeholder="Other…"
          aria-label="Other answer"
          value={other[step]}
          onChange={(e) => setOther((all) => all.map((v, i) => (i === step ? e.target.value : v)))}
        />
      </div>
      <div className="ask-actions">
        <button type="button" className="ghost-btn" onClick={() => onAnswer(null)}>Cancel <Kbd>Esc</Kbd></button>
        {step > 0 && <button type="button" className="ghost-btn" onClick={() => setStep(step - 1)}>Back</button>}
        <button type="button" className="primary-btn" disabled={!answered(step)} onClick={next}>
          {last ? "Submit" : "Next"} <Kbd>↵</Kbd>
        </button>
      </div>
    </div>
  );
}

function Secret({ label, hint, delivery, onAnswer }: { label: string; hint?: string; delivery: string; onAnswer: (a: unknown | null) => void }) {
  const [value, setValue] = useState("");
  const [shown, setShown] = useState(false);
  const onKey = (e: KeyboardEvent) => {
    if (e.key === "Escape") {
      e.preventDefault();
      e.stopPropagation();
      onAnswer(null);
    } else if (e.key === "Enter" && value) {
      e.preventDefault();
      e.stopPropagation();
      onAnswer({ value });
    }
  };
  return (
    <div onKeyDown={onKey} className="ask-inner">
      <div className="ask-head tone-waiting">
        <KeyRound size={15} aria-hidden />
        <span className="ask-title">Secret: <span className="mono">{label}</span></span>
        <span className="badge" title={delivery === "file" ? "The agent gets only the path of a file of mode 0600" : "The value enters the agent's context"}>
          {delivery === "file" ? <><FileLock2 size={11} aria-hidden /> file (0600)</> : delivery}
        </span>
      </div>
      {hint && <p className="ask-text muted">{hint}</p>}
      <div className="secret-row">
        <input
          className="text-input mono"
          type={shown ? "text" : "password"}
          autoComplete="off"
          spellCheck={false}
          aria-label={label}
          placeholder="Paste the value"
          value={value}
          onChange={(e) => setValue(e.target.value)}
        />
        <button type="button" className="icon-btn" aria-label={shown ? "Hide value" : "Show value"} onClick={() => setShown((s) => !s)}>
          {shown ? <EyeOff size={14} aria-hidden /> : <Eye size={14} aria-hidden />}
        </button>
      </div>
      <div className="ask-actions">
        <button type="button" className="ghost-btn" onClick={() => onAnswer(null)}>Cancel <Kbd>Esc</Kbd></button>
        <button type="button" className="primary-btn" disabled={!value} onClick={() => onAnswer({ value })}>Submit <Kbd>↵</Kbd></button>
      </div>
    </div>
  );
}
