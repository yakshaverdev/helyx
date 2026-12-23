//! The bindings of the Helyx client kit for Swift (`docs/features/client-kit.md`,
//! "Bindings for Swift" and "A remote server"): the network layer and the
//! operations of the desktop app, over UniFFI with proc macros and no UDL
//! file. A host starts a `Connection` for a local server, a pairing link, or
//! the state of a paired server, sends the operations that it exposes, and
//! receives the state on each change through its `NetListener` with UI blocks
//! already decoded into `BlockView`s and ask answers passed as typed
//! `AskAnswer`s. The snapshot also carries the providers, the worktrees, the
//! inbox of each record, and, once each, the replies of the git, checkpoint,
//! search, aside, handoff, and voice ops. One rule is of a mobile host: `Connection::became_active`
//! drops a socket that a suspend killed and connects again.

uniffi::setup_scaffolding!();

mod blocks;
mod connection;
mod convert;
mod types;

pub use blocks::{answer_json, answering, view};
pub use connection::{Connection, NetListener, PairingStorage, pairing_name};
pub use convert::HIDDEN_PROVIDER;
pub use types::{
    Ask, AskAnswer, Billing, Block, BlockView, Checkpoint, DiffHunk, DiffLine, DiffLineKind,
    DiffScope, FormAnswerItem, FormOption, FormQuestion, GitFile, Inbox, InboxState,
    InteractionMode, LiveSession, Message, ModelInfo, NetError, NewWorktree, OrganizeAction,
    Outcome, ParentKind, PermissionMode, Provider, ProviderReason, Queue, Record, RequestLine,
    RequestState, Role, Route, Row, SavedSession, SearchHit, SendOutcome, SessionState, Shown,
    Snapshot, Status, Transcribe, TurnOutcome, Usage, WireReply, Worktree,
};
