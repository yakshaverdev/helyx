import { Icon } from "./icons";
import { Markdown } from "./Markdown";
import { IconButton, Ring } from "./ui";

/** The answer of `/btw`. It never enters the thread. */
export function SideChatCard({ question, answer, onClose }: { question: string; answer: string | null; onClose: () => void }) {
  return (
    <section className="fcard fresh" aria-label="Side chat">
      <div className="fcard-top">
        <span className="fcard-title"><Icon name="aside" small />Side chat</span>
        <span className="fcard-note">Not part of the thread</span>
        <IconButton icon="x" small label="Close the side chat" onClick={onClose} />
      </div>
      <p className="fcard-q">{question}</p>
      {answer === null ? <span className="move agent"><Ring />Working</span> : <Markdown source={answer} />}
    </section>
  );
}

/** The draft of `/handoff`: the prompt of a new thread that continues this one. */
export function HandoffCard({ prompt, onStart, onEdit, onClose }: { prompt: string; onStart: () => void; onEdit: () => void; onClose: () => void }) {
  return (
    <section className="fcard fresh" aria-label="Handoff draft">
      <div className="fcard-top">
        <span className="fcard-title"><Icon name="handoff" small />Handoff draft</span>
        <span className="fcard-note">The prompt of a new thread</span>
        <IconButton icon="x" small label="Close the handoff draft" onClick={onClose} />
      </div>
      <div className="fcard-body scroll"><Markdown source={prompt} /></div>
      <div className="ask-acts">
        <button type="button" className="btn ink" onClick={onStart}>Start the thread</button>
        <button type="button" className="btn quiet" onClick={onEdit}>Edit in the composer</button>
      </div>
    </section>
  );
}
