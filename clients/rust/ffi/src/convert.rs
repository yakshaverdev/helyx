//! The conversions of the edge: each type of the core or of the network layer
//! becomes its owned record of `types`. A reference or a lifetime stays on
//! this side of the boundary.

use crate::types as ffi;
use helyx_client_core::event::TurnOutcome;
use helyx_client_core::fold::State;
use helyx_client_core::frame::{self, LiveSession, Reply, SavedSession};
use helyx_client_core::message::{Ask, Block, Message, Role};
use helyx_client_core::records;
use helyx_client_core::transcript::{Row, rows};
use helyx_client_core::ui_block::Shown;
use helyx_client_net::send::{SendId, SendOutcome};
use helyx_client_net::{RequestLine, Shared};

/// The provider that a host never offers: the test provider of the server, as
/// the desktop app hides it (`HIDDEN_PROVIDER`).
pub use helyx_client_core::frame::HIDDEN_PROVIDER;

/// The snapshot that the host receives: the state of `Shared`, with the
/// outcomes and the git and helper replies that it has not read, which the
/// snapshot takes.
pub fn snapshot(shared: &mut Shared) -> ffi::Snapshot {
    let followed = shared.followed.clone();
    let follow_line = followed.as_deref().and_then(|session| {
        let follow = shared.client.follow(session)?;
        helyx_client_net::follow_line(session, &follow)
    });
    let session = followed
        .as_deref()
        .and_then(|session| shared.client.state(session))
        .map(state);
    ffi::Snapshot {
        line: shared.line.clone(),
        follow_line,
        followed,
        live: shared.live.iter().map(live).collect(),
        records: (shared.client.records().rows().iter())
            .map(record)
            .collect(),
        records_more: shared.client.records().more(),
        records_feed: shared.records,
        saved: shared.saved.iter().map(saved).collect(),
        saved_next: shared.saved_next.clone(),
        requests: shared.requests.iter().map(request_line).collect(),
        outcomes: outcomes(std::mem::take(&mut shared.outcomes)),
        session,
        providers: (shared.providers.iter())
            .filter(|provider| provider.id != HIDDEN_PROVIDER)
            .map(provider)
            .collect(),
        worktrees: shared.worktrees.iter().map(worktree).collect(),
        replies: (std::mem::take(&mut shared.git).into_iter())
            .chain(std::mem::take(&mut shared.replies))
            .filter_map(|(send, value)| reply(send, value))
            .collect(),
    }
}

fn state(state: &State) -> ffi::SessionState {
    let asks: Vec<ffi::Ask> = state.asks.iter().map(ask).collect();
    let answering = crate::blocks::answering(&asks);
    ffi::SessionState {
        instance_id: state.instance_id.clone(),
        seq: state.seq.as_u64(),
        model: state.model.clone(),
        running: state.running,
        more: state.more,
        queue: ffi::Queue {
            steers: state.queue.steers,
            follow_ups: state.queue.follow_ups,
            running: state.queue.running,
            held: state.queue.held,
            waiting: state.queue.waiting,
        },
        notices: state.notices.clone(),
        asks,
        answering,
        rows: rows(&state.messages).into_iter().map(row).collect(),
        partial: state.partial.as_ref().map(message),
        ui_blocks: state.ui_blocks.iter().map(shown).collect(),
        outcome: state.outcome.as_ref().map(|outcome| match outcome {
            TurnOutcome::Done => ffi::TurnOutcome::Done,
            TurnOutcome::Aborted => ffi::TurnOutcome::Aborted,
            TurnOutcome::Error(text) => ffi::TurnOutcome::Error { text: text.clone() },
        }),
        usage: ffi::Usage {
            input: state.usage.input,
            output: state.usage.output,
            cache_read: state.usage.cache_read,
            cache_write: state.usage.cache_write,
            cost: state.usage.cost,
            context_tokens: state.context.as_ref().and_then(|context| context.tokens),
            context_window: state.context.as_ref().and_then(|context| context.window),
        },
    }
}

fn provider(provider: &frame::Provider) -> ffi::Provider {
    ffi::Provider {
        id: provider.id.clone(),
        harness: provider.harness,
        available: provider.available,
        models: provider.models.clone(),
        model_info: (provider.model_info.iter())
            .map(|info| ffi::ModelInfo {
                id: info.id.clone(),
                display_name: info.display_name.clone(),
                billing: match info.billing {
                    frame::Billing::Subscription => ffi::Billing::Subscription,
                    frame::Billing::Api => ffi::Billing::Api,
                    frame::Billing::Unknown => ffi::Billing::Unknown,
                },
                context_window: info.context_window,
                effort_levels: info.effort_levels.clone(),
                default_effort: info.default_effort.clone(),
                legacy: info.legacy,
            })
            .collect(),
        reason: provider.reason.map(|r| match r {
            frame::ProviderReason::NotFound => ffi::ProviderReason::NotFound,
            frame::ProviderReason::Unauthenticated => ffi::ProviderReason::Unauthenticated,
            frame::ProviderReason::NoModels => ffi::ProviderReason::NoModels,
            frame::ProviderReason::Unavailable => ffi::ProviderReason::Unavailable,
        }),
    }
}

fn worktree(worktree: &frame::Worktree) -> ffi::Worktree {
    ffi::Worktree {
        path: worktree.path.clone(),
        branch: worktree.branch.clone(),
        head: worktree.head.clone(),
        dirty: worktree.dirty,
        ahead: worktree.ahead,
        behind: worktree.behind,
    }
}

/// The reply that the host takes, of a git or helper op; none for a reply
/// that the network layer keeps elsewhere.
fn reply(send: Option<u64>, reply: Reply) -> Option<ffi::WireReply> {
    Some(match reply {
        Reply::GitDiff {
            diff,
            truncated,
            files,
        } => ffi::WireReply::GitDiff {
            send: send.unwrap_or(0),
            diff,
            truncated,
            files: (files.into_iter())
                .map(|file| ffi::GitFile {
                    path: file.path,
                    status: file.status,
                    added: file.added,
                    removed: file.removed,
                })
                .collect(),
        },
        Reply::GitCommit(sha) => ffi::WireReply::GitCommit { sha },
        Reply::GitPush(output) => ffi::WireReply::GitPush { output },
        Reply::Aside(text) => ffi::WireReply::Aside { text },
        Reply::Handoff {
            prompt,
            source_session,
        } => ffi::WireReply::Handoff {
            prompt,
            source_session,
        },
        Reply::SessionsSearch(hits) => ffi::WireReply::SessionsSearch {
            hits: (hits.into_iter())
                .map(|hit| ffi::SearchHit {
                    id: hit.id,
                    cwd: hit.cwd,
                    model: hit.model,
                    mtime: hit.mtime,
                    snippet: hit.snippet,
                })
                .collect(),
        },
        Reply::MobileManifest(json) => ffi::WireReply::MobileManifest { send: send?, json },
        Reply::Transcript(text) => ffi::WireReply::Transcript { text },
        Reply::CheckpointsList(list) => ffi::WireReply::CheckpointsList {
            send: send?,
            checkpoints: (list.into_iter())
                .map(|info| ffi::Checkpoint {
                    turn_id: info.turn_id,
                    ref_name: info.ref_name,
                    sha: info.sha,
                    created_at: info.created_at,
                })
                .collect(),
        },
        Reply::CheckpointsDiff { diff, truncated } => ffi::WireReply::CheckpointsDiff {
            send: send.unwrap_or(0),
            diff,
            truncated,
        },
        Reply::CheckpointsRestore { turn_id } => ffi::WireReply::CheckpointsRestore { turn_id },
        Reply::Custom { op, result } => ffi::WireReply::Custom {
            send: send?,
            op,
            json: result.encode(),
        },
        _ => return None,
    })
}

fn live(live: &LiveSession) -> ffi::LiveSession {
    ffi::LiveSession {
        id: live.id.clone(),
        instance_id: live.instance_id.clone(),
        cwd: live.cwd.clone(),
        model: live.model.clone(),
        running: live.running,
    }
}

fn saved(saved: &SavedSession) -> ffi::SavedSession {
    ffi::SavedSession {
        id: saved.id.clone(),
        cwd: saved.cwd.clone(),
        model: saved.model.clone(),
        mtime: saved.mtime,
        prompt: saved.prompt.clone(),
    }
}

fn record(record: &records::Record) -> ffi::Record {
    ffi::Record {
        session: record.session.clone(),
        title: record.title.clone(),
        prompt: record.prompt.clone(),
        cwd: record.cwd.clone(),
        model: record.model.clone(),
        status: match record.status {
            records::Status::Idle => ffi::Status::Idle,
            records::Status::Running => ffi::Status::Running,
            records::Status::Waiting => ffi::Status::Waiting,
            records::Status::Stopped => ffi::Status::Stopped,
        },
        parent: record.parent.as_ref().map(|parent| parent.session.clone()),
        parent_kind: record.parent.as_ref().map(|parent| match parent.kind {
            records::ParentKind::Child => ffi::ParentKind::Child,
            records::ParentKind::Thread => ffi::ParentKind::Thread,
        }),
        active_at: record.active_at,
        project: record.project.clone(),
        labels: record.labels.clone(),
        archived: record.archived,
        created_at: record.created_at,
        updated_at: record.updated_at,
        owner: record.owner.name.clone(),
        inbox: ffi::Inbox {
            pinned: record.inbox.pinned,
            snoozed_until: record.inbox.snoozed_until,
            settled_at: record.inbox.settled_at,
            archived_at: record.inbox.archived_at,
            last_read_seq: record.inbox.last_read_seq,
            state: match record.inbox.state {
                records::InboxState::Working => ffi::InboxState::Working,
                records::InboxState::Waiting => ffi::InboxState::Waiting,
                records::InboxState::Active => ffi::InboxState::Active,
                records::InboxState::Settled => ffi::InboxState::Settled,
                records::InboxState::Archived => ffi::InboxState::Archived,
            },
            unread: record.inbox.unread,
        },
    }
}

fn request_line(line: &RequestLine) -> ffi::RequestLine {
    ffi::RequestLine {
        id: line.id.clone(),
        op: line.op.to_owned(),
        label: line.label.clone(),
        state: match &line.state {
            helyx_client_net::RequestState::Pending => ffi::RequestState::Pending,
            helyx_client_net::RequestState::Ok => ffi::RequestState::Ok,
            helyx_client_net::RequestState::Error { code, text } => ffi::RequestState::Error {
                code: code.clone(),
                text: text.clone(),
            },
            helyx_client_net::RequestState::Unknown => ffi::RequestState::Unknown,
        },
        send: line.send,
    }
}

/// Collapses multiple outcomes for the same send in one drained batch, keeping
/// the latest outcome (e.g. `Ok`/`Failed` over an earlier `Pending`).
fn outcomes(drained: Vec<(SendId, SendOutcome)>) -> Vec<ffi::Outcome> {
    let mut out: Vec<ffi::Outcome> = Vec::with_capacity(drained.len());
    for (send, outcome) in drained {
        let outcome = send_outcome(outcome);
        if let Some(existing) = out.iter_mut().find(|o| o.send == send) {
            existing.outcome = outcome;
        } else {
            out.push(ffi::Outcome { send, outcome });
        }
    }
    out
}

fn send_outcome(outcome: SendOutcome) -> ffi::SendOutcome {
    match outcome {
        SendOutcome::Pending => ffi::SendOutcome::Pending,
        SendOutcome::Ok => ffi::SendOutcome::Ok,
        SendOutcome::Failed(reason) => ffi::SendOutcome::Failed { reason },
    }
}

fn ask(ask: &Ask) -> ffi::Ask {
    ffi::Ask {
        ask_id: ask.ask_id.clone(),
        call_id: ask.call_id.clone(),
        tool: ask.tool.clone(),
        request: crate::blocks::view(&ask.request),
    }
}

fn shown(shown: &Shown) -> ffi::Shown {
    ffi::Shown {
        call_id: shown.call_id.clone(),
        key: shown.key.clone(),
        block: crate::blocks::view(&shown.block),
    }
}

fn row(row: Row<'_>) -> ffi::Row {
    match row {
        Row::Message(message) => ffi::Row::Message {
            message: self::message(message),
        },
        Row::Call { call, result } => ffi::Row::Call {
            call: block(call),
            result: result.map(self::message),
        },
        Row::Orphan(message) => ffi::Row::Orphan {
            message: self::message(message),
        },
    }
}

fn message(message: &Message) -> ffi::Message {
    ffi::Message {
        id: message.id.clone(),
        role: match message.role {
            Role::User => ffi::Role::User,
            Role::Assistant => ffi::Role::Assistant,
            Role::ToolResult => ffi::Role::ToolResult,
        },
        content: message.content.iter().map(block).collect(),
        model: message.model.clone(),
        stop_reason: message.stop_reason.clone(),
        tool_call_id: message.tool_call_id.clone(),
        tool_name: message.tool_name.clone(),
        is_error: message.is_error,
        ui_blocks: message.ui_blocks.iter().map(crate::blocks::view).collect(),
    }
}

fn block(block: &Block) -> ffi::Block {
    match block {
        Block::Text(text) => ffi::Block::Text { text: text.clone() },
        Block::Thinking(text) => ffi::Block::Thinking { text: text.clone() },
        Block::ToolCall {
            id,
            name,
            arguments,
        } => ffi::Block::ToolCall {
            id: id.clone(),
            name: name.clone(),
            arguments: arguments.encode(),
        },
        Block::Unknown(kind) => ffi::Block::Unknown { kind: kind.clone() },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn snapshot_collapses_pending_and_terminal_outcomes_for_same_send() {
        let mut shared = Shared::new();
        shared.outcomes.push((1, SendOutcome::Pending));
        shared.outcomes.push((2, SendOutcome::Pending));
        shared.outcomes.push((1, SendOutcome::Ok));
        shared.outcomes.push((3, SendOutcome::Pending));
        shared
            .outcomes
            .push((3, SendOutcome::Failed("denied".into())));

        let snap = snapshot(&mut shared);
        assert!(shared.outcomes.is_empty());
        assert_eq!(
            snap.outcomes,
            vec![
                ffi::Outcome {
                    send: 1,
                    outcome: ffi::SendOutcome::Ok,
                },
                ffi::Outcome {
                    send: 2,
                    outcome: ffi::SendOutcome::Pending,
                },
                ffi::Outcome {
                    send: 3,
                    outcome: ffi::SendOutcome::Failed {
                        reason: "denied".into(),
                    },
                },
            ]
        );
    }
}
