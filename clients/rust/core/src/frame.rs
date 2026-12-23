//! The server frames of protocol 20 after the handshake: `res`, `event`,
//! `session_end`, and the records feed frames, each checked by the schema of
//! `docs/features/wire-protocol.md`. A `res` is read by the op of its
//! request, which the caller keeps by `id`: by the schema of a typed op, or
//! with no schema for a custom op (`Sent`).
use crate::check::{
    Broken, Checked, boolean, field, id, int_key, int_or_null, list_of, object, one_of, optional,
    optional_bool, optional_one_of, string, string_or_null, strings,
};
use crate::event::{Event, parse_event};
use crate::json::Json;
use crate::message::{Message, Snapshot};
use crate::records::{self, Record, RecordFrame};

#[derive(Debug, Clone, PartialEq)]
pub enum Subscribed {
    Snapshot(Box<Snapshot>),
    Replay(Vec<Event>),
}

#[derive(Debug, Clone, PartialEq)]
pub struct SavedSession {
    pub id: String,
    pub cwd: Option<String>,
    pub model: String,
    pub mtime: u64,
    pub prompt: String,
}

#[derive(Debug, Clone, PartialEq)]
pub struct LiveSession {
    pub id: String,
    pub instance_id: String,
    pub cwd: Option<String>,
    pub model: String,
    pub running: bool,
}

/// The test provider that a test server registers; client apps never offer it.
pub const HIDDEN_PROVIDER: &str = "fake";

/// Why a provider is unavailable or has no models, when reported by the server.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProviderReason {
    NotFound,
    Unauthenticated,
    NoModels,
    Unavailable,
}

/// A provider plugin of the server, from `providers.list`.
#[derive(Debug, Clone, PartialEq)]
pub struct Provider {
    pub id: String,
    /// A harness runs its own program (`"harness"`); else an API (`"api"`).
    pub harness: bool,
    /// The local check of the server: its key or its program is there.
    pub available: bool,
    pub models: Vec<String>,
    /// The facts of each of `models`, in their order; empty from a server
    /// that sends no `model_info`.
    pub model_info: Vec<ModelInfo>,
    /// Optional reason why the provider is unavailable or has no models.
    pub reason: Option<ProviderReason>,
}

/// How a model is billed, from `providers.list`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Billing {
    /// Confirmed subscription plan.
    Subscription,
    /// Metered API calls billed directly by key.
    Api,
    /// Managed by the CLI or external provider (billing method not known to Helyx).
    Unknown,
}

/// The facts of one model of a provider, from `providers.list`.
#[derive(Debug, Clone, PartialEq)]
pub struct ModelInfo {
    pub id: String,
    pub display_name: String,
    /// Confirmed subscription, direct metered API, or managed by the provider.
    pub billing: Billing,
    pub context_window: Option<u64>,
    /// The efforts of `set_model` and `start` for the model; empty for none.
    pub effort_levels: Vec<String>,
    pub default_effort: Option<String>,
    /// Older than the provider's current generation: a picker puts it behind
    /// "Show more". False from a server that sends no `legacy`.
    pub legacy: bool,
}

fn parse_model_info(value: &Json) -> Checked<ModelInfo> {
    let item = object(value, "model info")?;
    let billing = match one_of(
        item,
        "billing",
        &["subscription", "api", "unknown"],
        "model info",
    )? {
        "subscription" => Billing::Subscription,
        "api" => Billing::Api,
        _ => Billing::Unknown,
    };
    Ok(ModelInfo {
        id: string(item, "id", "model info")?.to_owned(),
        display_name: string(item, "display_name", "model info")?.to_owned(),
        billing,
        context_window: int_or_null(item, "context_window", "model info")?,
        effort_levels: strings(item, "effort_levels", "model info")?,
        default_effort: string_or_null(item, "default_effort", "model info")?.map(str::to_owned),
        legacy: optional_bool(item, "legacy", "model info")?,
    })
}

/// The worktree that a `start` with a worktree made.
#[derive(Debug, Clone, PartialEq)]
pub struct StartedWorktree {
    pub path: String,
    /// `helyx/<branch>`.
    pub branch: String,
}

/// A saved session that a `sessions.search` found, with the text around its
/// best match.
#[derive(Debug, Clone, PartialEq)]
pub struct SearchHit {
    pub id: String,
    pub cwd: Option<String>,
    pub model: String,
    pub mtime: u64,
    pub snippet: String,
}

/// A worktree of a repository, from `worktrees.list`.
#[derive(Debug, Clone, PartialEq)]
pub struct Worktree {
    pub path: String,
    /// None when the head is detached.
    pub branch: Option<String>,
    /// None before the first commit.
    pub head: Option<String>,
    /// The changed and untracked files.
    pub dirty: u64,
    /// The commits ahead of and behind the upstream; None with no upstream.
    pub ahead: Option<u64>,
    pub behind: Option<u64>,
}

/// A changed file of a `git.diff`.
#[derive(Debug, Clone, PartialEq)]
pub struct GitFile {
    pub path: String,
    /// `added`, `modified`, `deleted`, or `untracked`.
    pub status: String,
    /// None for a binary or an untracked file.
    pub added: Option<u64>,
    pub removed: Option<u64>,
}

/// A turn checkpoint of a session, from `checkpoints.list`.
#[derive(Debug, Clone, PartialEq)]
pub struct CheckpointInfo {
    pub turn_id: String,
    /// `refs/helyx/checkpoints/<session>/<turn_id>`.
    pub ref_name: String,
    pub sha: String,
    /// POSIX milliseconds.
    pub created_at: u64,
}

/// A paired peer of the public listener, from `pair.list`.
#[derive(Debug, Clone, PartialEq)]
pub struct PairedPeer {
    /// `"client"`.
    pub kind: String,
    pub name: String,
    /// POSIX seconds.
    pub created_at: u64,
    /// The peer has a connection to the server now.
    pub connected: bool,
}

/// The result of a request, by its op.
#[derive(Debug, Clone, PartialEq)]
pub enum Reply {
    Subscribe {
        sub: String,
        subscribed: Subscribed,
    },
    Session(String),
    /// A `start` with a worktree: the session and its worktree.
    WorktreeSession {
        session: String,
        worktree: StartedWorktree,
    },
    Worktrees(Vec<Worktree>),
    /// A `git.diff`: the unified diff text and its files; `truncated` when
    /// the server cut either.
    GitDiff {
        diff: String,
        truncated: bool,
        files: Vec<GitFile>,
    },
    /// A `git.commit`: the sha of the new commit.
    GitCommit(String),
    /// A `git.push`: the end of the git output.
    GitPush(String),
    /// A `checkpoints.list`: the checkpoints of the session, newest first.
    CheckpointsList(Vec<CheckpointInfo>),
    /// A `checkpoints.diff`: the unified diff; `truncated` when the server
    /// cut it.
    CheckpointsDiff {
        diff: String,
        truncated: bool,
    },
    /// A `checkpoints.restore`: the turn whose checkpoint the work tree has
    /// now.
    CheckpointsRestore {
        turn_id: String,
    },
    /// A `voice.transcribe`: the transcript.
    Transcript(String),
    /// A `sessions.search`: the hits, best match first.
    SessionsSearch(Vec<SearchHit>),
    /// A `session.aside`: the answer to the side question.
    Aside(String),
    /// A `session.handoff`: the draft prompt and the session it came from.
    Handoff {
        prompt: String,
        source_session: String,
    },
    SessionsLive(Vec<LiveSession>),
    Providers(Vec<Provider>),
    SessionsSaved {
        items: Vec<SavedSession>,
        next: Option<String>,
    },
    History {
        messages: Vec<Message>,
        /// The `before` of the page before it; `None` when older messages
        /// exist no more (`more` of the wire).
        next: Option<String>,
    },
    /// The records of the user, waiting first; `more` says that the user
    /// owns more.
    Records {
        records: Vec<Record>,
        more: bool,
    },
    /// The record after a `session.organize`.
    Record(Box<Record>),
    /// A `pair.create`: the link, and how long it stays valid.
    PairCreated {
        link: String,
        expires_ms: u64,
    },
    /// A `pair.list`: the paired peers, by kind and name.
    PairList {
        peers: Vec<PairedPeer>,
    },
    /// A `pair.revoke`: the peer is no longer paired.
    PairRevoked,
    MobileManifest(String),
    /// The result of a custom op (`Operation::custom`): its op, and the
    /// result object as the server sent it.
    Custom {
        op: String,
        result: Json,
    },
    Empty,
}

/// The op of a request in flight, which says how its `res` is read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Sent<'a> {
    /// A typed op: the result has the shape of the schema; core ops validate
    /// error codes against `ERROR_CODES`, while known optional extension ops
    /// accept `ext_error_code` via `custom_code`.
    Known(&'static str),
    /// A custom op (`Operation::custom`), whatever its name: the result is
    /// any JSON object, and the error has any code of the form of a wire
    /// code, so an extension of a product gives its own codes.
    Custom(&'a str),
}

/// The largest error code of a custom op, in bytes.
pub const MAX_CODE_BYTES: usize = 64;

#[derive(Debug, Clone, PartialEq)]
pub enum ServerFrame {
    Res {
        id: String,
        result: Result<Reply, (String, String)>,
    },
    Event {
        sub: String,
        event: Box<Event>,
    },
    SessionEnd {
        sub: String,
        crashed: bool,
    },
    /// A `record` or `records` frame of the records feed, or its end.
    Record(RecordFrame),
    /// The records subscription ended without the client's unsubscribe.
    RecordsEnd,
}

pub const OPS: &[&str] = &[
    "sessions.live",
    "providers.list",
    "sessions.saved",
    "start",
    "resume",
    "subscribe",
    "unsubscribe",
    "history",
    "prompt",
    "steer",
    "follow_up",
    "abort",
    "set_model",
    "set_mode",
    "compact",
    "stop",
    "answer",
    "session.organize",
    "records.subscribe",
    "records.unsubscribe",
    "worktrees.list",
    "worktrees.remove",
    "git.diff",
    "git.commit",
    "git.push",
    "checkpoints.list",
    "checkpoints.diff",
    "checkpoints.restore",
    "voice.transcribe",
    "sessions.search",
    "session.aside",
    "session.handoff",
    "pair.create",
    "pair.list",
    "pair.revoke",
    "mobile.manifest",
    "mobile.health",
    "push.register",
    "push.unregister",
];

/// Optional extension ops whose typed replies this client knows, while still
/// allowing extension-specific error codes (`ext_error_code`) without breaking
/// the connection.
const EXTENSION_OPS: &[&str] = &[
    "worktrees.list",
    "worktrees.remove",
    "git.diff",
    "git.commit",
    "git.push",
    "checkpoints.list",
    "checkpoints.diff",
    "checkpoints.restore",
    "voice.transcribe",
    "mobile.manifest",
    "mobile.health",
    "push.register",
    "push.unregister",
];

/// The statuses of a `git_file`.
const GIT_STATUSES: &[&str] = &["added", "modified", "deleted", "untracked"];

/// The error codes of the wire (`test/fixtures/wire/bounds.json`).
pub const ERROR_CODES: &[&str] = &[
    "unknown_op",
    "bad_params",
    "busy",
    "timeout",
    "failed",
    "session_not_found",
    "too_many_sessions",
    "too_many_subscriptions",
    "unknown_sub",
    "instance_changed",
    "unknown_message",
    "invalid_cwd",
    "invalid_model_ref",
    "unknown_provider",
    "not_found",
    "start_failed",
    "invalid_utf8",
    "invalid_origin",
    "queue_full",
    "turn_running",
    "text_too_large",
    "invalid_answer",
    "not_waiting",
    // The codes of a Hub (protocol 6, `docs/features/hub.md`).
    "forbidden",
    "too_many_records",
    "too_many_projects",
    "unknown_project",
    "unknown_token",
    // The codes of the schedules of a Hub (protocol 7, #870).
    "too_many_schedules",
    "unknown_schedule",
    // The codes of the event subscriptions of a Hub (protocol 9, #921).
    "too_many_event_subscriptions",
    "unknown_subscription",
    // The codes of the pairing of a runner (protocol 15, #927).
    "too_many_links",
    "no_public_listener",
    // The code of the worktrees (protocol 17, #981).
    "dirty_worktree",
    // The code of a server with no voice transcriber (protocol 17, #983).
    "unavailable",
];

/// Checks a frame after `welcome`. `op_of` gives the op of the request with
/// that id; a `res` of no request in flight is a break.
pub fn parse<'a>(
    value: &Json,
    op_of: impl FnOnce(&str) -> Option<Sent<'a>>,
) -> Checked<ServerFrame> {
    let map = object(value, "frame")?;
    match string(map, "type", "frame type")? {
        "res" => {
            let req = id(map, "id", "res id")?;
            let sent = op_of(req).ok_or(Broken("res of no request"))?;
            let result = if boolean(map, "ok", "res ok")? {
                let result = object(field(map, "result", "res result")?, "res result")?;
                Ok(match sent {
                    Sent::Known(op) => parse_result(op, result)?,
                    Sent::Custom(op) => Reply::Custom {
                        op: op.to_owned(),
                        result: result.clone(),
                    },
                })
            } else {
                let error = object(field(map, "error", "res error")?, "res error")?;
                let code = match sent {
                    Sent::Known(op) if EXTENSION_OPS.contains(&op) => custom_code(error)?,
                    Sent::Known(_) => one_of(error, "code", ERROR_CODES, "res error code")?,
                    Sent::Custom(_) => custom_code(error)?,
                };
                Err((
                    code.to_owned(),
                    string(error, "text", "res error text")?.to_owned(),
                ))
            };
            Ok(ServerFrame::Res {
                id: req.to_owned(),
                result,
            })
        }
        "event" => Ok(ServerFrame::Event {
            sub: string(map, "sub", "event sub")?.to_owned(),
            event: Box::new(parse_event(field(map, "event", "event")?)?),
        }),
        "session_end" => Ok(ServerFrame::SessionEnd {
            sub: string(map, "sub", "session_end sub")?.to_owned(),
            crashed: one_of(map, "reason", &["stopped", "crashed"], "session_end reason")?
                == "crashed",
        }),
        "record" | "records" => Ok(ServerFrame::Record(records::parse_frame(value)?)),
        "records_end" => Ok(ServerFrame::RecordsEnd),
        _ => Err(Broken("frame type")),
    }
}

/// The error code of a custom op: 1 to `MAX_CODE_BYTES` printable non-space
/// ASCII bytes without `:` (covering `todo_list_full`, `not-found`, `todo.full`).
/// Any other string code from an extension degrades to `"failed"` for that
/// request rather than dropping the connection.
fn custom_code(error: &Json) -> Checked<&str> {
    let code = string(error, "code", "res error code")?;
    let valid = !code.is_empty()
        && code.len() <= MAX_CODE_BYTES
        && code.bytes().all(|b| b.is_ascii_graphic() && b != b':');
    if valid { Ok(code) } else { Ok("failed") }
}

// Verifies the manifest shape and Ed25519 signature over its canonical payload.
// Pinning `publicKey` across manifests belongs to the stateful network layer
// (`helyx_client_net`), which compares it to the paired server's pinned key.
fn verified_manifest(map: &Json) -> Checked<String> {
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    use ring::signature::{ED25519, UnparsedPublicKey};
    let value = |name| string(map, name, "mobile.manifest");
    let decode = |name| {
        URL_SAFE_NO_PAD
            .decode(value(name)?)
            .map_err(|_| Broken("mobile signature"))
    };
    let hash = value("sha256")?;
    if hash.len() != 64 || !hash.bytes().all(|c| c.is_ascii_hexdigit()) {
        return Err(Broken("mobile hash"));
    }
    let fields = [
        value("version")?,
        value("runtimeVersion")?,
        value("platform")?,
        hash,
    ];
    if fields
        .iter()
        .any(|field| field.is_empty() || field.contains('|'))
    {
        return Err(Broken("mobile manifest"));
    }
    UnparsedPublicKey::new(&ED25519, decode("publicKey")?)
        .verify(fields.join("|").as_bytes(), &decode("signature")?)
        .map_err(|_| Broken("mobile signature"))?;
    Ok(map.encode())
}

/// Extracts the base64url Ed25519 `publicKey` from a verified mobile manifest JSON.
pub fn manifest_public_key(manifest_json: &str) -> Option<String> {
    let value = crate::json::decode(manifest_json).ok()?;
    value
        .get("publicKey")
        .and_then(Json::as_str)
        .map(str::to_owned)
}

#[test]
fn signed_bundle_rejects_changed_content() {
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    use ring::signature::{Ed25519KeyPair, KeyPair};
    let key = Ed25519KeyPair::from_seed_unchecked(&[9; 32]).unwrap();
    let hash = "ab".repeat(32);
    let signed = key.sign(format!("2|1|ios|{hash}").as_bytes());
    let manifest = serde_json::json!({
        "version": "2", "runtimeVersion": "1", "platform": "ios", "sha256": hash,
        "publicKey": URL_SAFE_NO_PAD.encode(key.public_key()),
        "signature": URL_SAFE_NO_PAD.encode(signed)
    })
    .to_string();
    let parse = |text: &str| verified_manifest(&crate::json::decode(text).unwrap());
    assert!(parse(&manifest).is_ok());
    assert!(parse(&manifest.replace("ios", "android")).is_err());
    assert!(parse(&manifest.replace(&hash, &"ff".repeat(32))).is_err());
}

fn parse_result(op: &str, map: &Json) -> Checked<Reply> {
    Ok(match op {
        "subscribe" => {
            let sub = string(map, "sub", "subscribe sub")?.to_owned();
            let subscribed = match (map.get("snapshot"), map.get("replay")) {
                (Some(snapshot), None) => {
                    Subscribed::Snapshot(Box::new(Snapshot::parse(snapshot)?))
                }
                (None, Some(_)) => {
                    Subscribed::Replay(list_of(map, "replay", "replay", parse_event)?)
                }
                _ => return Err(Broken("subscribe result")),
            };
            Reply::Subscribe { sub, subscribed }
        }
        "start" if map.get("worktree").is_some() => {
            let worktree = object(field(map, "worktree", "worktree")?, "worktree")?;
            Reply::WorktreeSession {
                session: string(map, "session", "session")?.to_owned(),
                worktree: StartedWorktree {
                    path: string(worktree, "path", "worktree")?.to_owned(),
                    branch: string(worktree, "branch", "worktree")?.to_owned(),
                },
            }
        }
        "start" | "resume" => Reply::Session(string(map, "session", "session")?.to_owned()),
        "worktrees.list" => {
            Reply::Worktrees(list_of(map, "worktrees", "worktrees.list", |value| {
                let item = object(value, "worktree")?;
                Ok(Worktree {
                    path: string(item, "path", "worktree")?.to_owned(),
                    branch: string_or_null(item, "branch", "worktree")?.map(str::to_owned),
                    head: string_or_null(item, "head", "worktree")?.map(str::to_owned),
                    dirty: int_key(item, "dirty", "worktree")?,
                    ahead: int_or_null(item, "ahead", "worktree")?,
                    behind: int_or_null(item, "behind", "worktree")?,
                })
            })?)
        }
        "git.diff" => Reply::GitDiff {
            diff: string(map, "diff", "git.diff")?.to_owned(),
            truncated: boolean(map, "truncated", "git.diff")?,
            files: list_of(map, "files", "git.diff", |value| {
                let item = object(value, "git file")?;
                Ok(GitFile {
                    path: string(item, "path", "git file")?.to_owned(),
                    status: one_of(item, "status", GIT_STATUSES, "git file")?.to_owned(),
                    added: int_or_null(item, "added", "git file")?,
                    removed: int_or_null(item, "removed", "git file")?,
                })
            })?,
        },
        "git.commit" => Reply::GitCommit(string(map, "sha", "git.commit")?.to_owned()),
        "git.push" => Reply::GitPush(string(map, "output", "git.push")?.to_owned()),
        "checkpoints.list" => {
            Reply::CheckpointsList(list_of(map, "checkpoints", "checkpoints.list", |value| {
                let item = object(value, "checkpoint")?;
                Ok(CheckpointInfo {
                    turn_id: string(item, "turn_id", "checkpoint")?.to_owned(),
                    ref_name: string(item, "ref", "checkpoint")?.to_owned(),
                    sha: string(item, "sha", "checkpoint")?.to_owned(),
                    created_at: int_key(item, "created_at", "checkpoint")?,
                })
            })?)
        }
        "checkpoints.diff" => Reply::CheckpointsDiff {
            diff: string(map, "diff", "checkpoints.diff")?.to_owned(),
            truncated: boolean(map, "truncated", "checkpoints.diff")?,
        },
        "checkpoints.restore" => {
            if !boolean(map, "restored", "checkpoints.restore")? {
                return Err(Broken("checkpoints.restore restored"));
            }
            Reply::CheckpointsRestore {
                turn_id: string(map, "turn_id", "checkpoints.restore")?.to_owned(),
            }
        }
        "voice.transcribe" => {
            Reply::Transcript(string(map, "text", "voice.transcribe")?.to_owned())
        }
        "sessions.search" => {
            Reply::SessionsSearch(list_of(map, "items", "sessions.search", |value| {
                let item = object(value, "search hit")?;
                Ok(SearchHit {
                    id: string(item, "id", "search hit")?.to_owned(),
                    cwd: string_or_null(item, "cwd", "search hit")?.map(str::to_owned),
                    model: string(item, "model", "search hit")?.to_owned(),
                    mtime: int_key(item, "mtime", "search hit")?,
                    snippet: string(item, "snippet", "search hit")?.to_owned(),
                })
            })?)
        }
        "session.aside" => Reply::Aside(string(map, "text", "session.aside")?.to_owned()),
        "session.handoff" => Reply::Handoff {
            prompt: string(map, "prompt", "session.handoff")?.to_owned(),
            source_session: string(map, "source_session", "session.handoff")?.to_owned(),
        },
        "sessions.live" => {
            Reply::SessionsLive(list_of(map, "sessions", "sessions.live", |value| {
                let item = object(value, "live session")?;
                Ok(LiveSession {
                    id: string(item, "id", "live session")?.to_owned(),
                    instance_id: string(item, "instance_id", "live session")?.to_owned(),
                    cwd: string_or_null(item, "cwd", "live session")?.map(str::to_owned),
                    model: string(item, "model", "live session")?.to_owned(),
                    running: one_of(item, "status", &["idle", "running"], "live session")?
                        == "running",
                })
            })?)
        }
        "providers.list" => {
            Reply::Providers(list_of(map, "providers", "providers.list", |value| {
                let item = object(value, "provider")?;
                Ok(Provider {
                    id: string(item, "id", "provider")?.to_owned(),
                    harness: one_of(item, "kind", &["api", "harness"], "provider")? == "harness",
                    available: boolean(item, "available", "provider")?,
                    models: strings(item, "models", "provider")?,
                    model_info: match optional(item, "model_info") {
                        Some(_) => list_of(item, "model_info", "provider", parse_model_info)?,
                        None => Vec::new(),
                    },
                    reason: optional_one_of(
                        item,
                        "reason",
                        &["not_found", "unauthenticated", "no_models", "unavailable"],
                        "provider",
                    )?
                    .map(|r| match r {
                        "not_found" => ProviderReason::NotFound,
                        "unauthenticated" => ProviderReason::Unauthenticated,
                        "no_models" => ProviderReason::NoModels,
                        _ => ProviderReason::Unavailable,
                    }),
                })
            })?)
        }
        "sessions.saved" => Reply::SessionsSaved {
            items: list_of(map, "items", "sessions.saved", |value| {
                let item = object(value, "saved session")?;
                Ok(SavedSession {
                    id: string(item, "id", "saved session")?.to_owned(),
                    cwd: string_or_null(item, "cwd", "saved session")?.map(str::to_owned),
                    model: string(item, "model", "saved session")?.to_owned(),
                    mtime: int_key(item, "mtime", "saved session")?,
                    prompt: string(item, "prompt", "saved session")?.to_owned(),
                })
            })?,
            next: string_or_null(map, "next", "sessions.saved next")?.map(str::to_owned),
        },
        "history" => Reply::History {
            messages: list_of(map, "messages", "history", Message::parse)?,
            next: string_or_null(map, "next", "history next")?.map(str::to_owned),
        },
        // The first list and each full list of the records feed
        // (`docs/features/live-records.md`).
        "records.subscribe" => Reply::Records {
            records: list_of(map, "records", "records.subscribe", records::parse_record)?,
            more: boolean(map, "more", "records.subscribe more")?,
        },
        "session.organize" => Reply::Record(Box::new(records::parse_record(field(
            map,
            "record",
            "session.organize",
        )?)?)),
        "pair.create" => Reply::PairCreated {
            link: string(map, "link", "pair.create")?.to_owned(),
            expires_ms: int_key(map, "expires_ms", "pair.create")?,
        },
        "pair.list" => Reply::PairList {
            peers: list_of(map, "peers", "pair.list", |value| {
                let item = object(value, "peer")?;
                Ok(PairedPeer {
                    kind: one_of(item, "kind", &["client"], "peer")?.to_owned(),
                    name: string(item, "name", "peer")?.to_owned(),
                    created_at: int_key(item, "created_at", "peer")?,
                    connected: boolean(item, "connected", "peer")?,
                })
            })?,
        },
        "pair.revoke" => Reply::PairRevoked,
        "mobile.manifest" => Reply::MobileManifest(verified_manifest(map)?),
        _ => Reply::Empty,
    })
}
