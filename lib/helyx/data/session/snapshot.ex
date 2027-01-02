defmodule Helyx.Session.Snapshot do
  @moduledoc """
  Session state at a single event, returned by `Helyx.Session.subscribe/2`.

    * `instance_id` – session instance id; reconnecting clients drop events
      with a different `instance_id`.
    * `seq` – sequence number of the last event sent before the snapshot (`0`
      if none); reconnecting clients drop later events at or below `seq`.
    * `messages` – transcript oldest first, or the newest messages when `tail`
      is requested (cut before a user or assistant message).
    * `older` – count of older messages omitted from `messages` (`0` when
      complete); fetch them with `Helyx.Session.history/4`.
    * `turn` – `nil`, or the running turn (`id`, partial assistant message or
      `nil`, and `elapsed_ms` by the session's clock).
    * `model` – current `provider/model` ref.
    * `permission_mode` and `interaction_mode` – modes for the next turn.
    * `queue` – counts of queued steers, follow-ups, running background runs,
      and held/waiting background ends (`Helyx.Event` `:queue_update`).
    * `persisting` – `true` while the session persists to `Helyx.Store`;
      `false` for in-memory sessions or after a write failure stops saving.
    * `usage` and `context` – totals and context state across the full
      transcript, including messages omitted by `tail` (`Helyx.Session.Totals`).
    * `asks` – open tool/hook asks for the turn, oldest first (`Helyx.Event`).
    * `activated` – activated deferred tool names in drop order.

  Clients act as tolerant readers and ignore unknown event types and fields.
  """

  @enforce_keys [
    :instance_id,
    :seq,
    :messages,
    :turn,
    :model,
    :queue,
    :persisting,
    :usage,
    :context
  ]
  defstruct @enforce_keys ++
              [
                asks: [],
                older: 0,
                activated: [],
                permission_mode: nil,
                interaction_mode: nil
              ]

  @type ask :: %{
          required(:ask_id) => String.t(),
          required(:call_id) => String.t(),
          required(:tool) => String.t(),
          required(:request) => map(),
          optional(:execution_id) => String.t(),
          optional(:parent_execution_id) => String.t()
        }

  @type turn :: %{
          required(:id) => String.t(),
          required(:partial) => Helyx.Message.t() | nil,
          required(:elapsed_ms) => non_neg_integer(),
          optional(:suspended) => boolean()
        }

  @type t :: %__MODULE__{
          instance_id: String.t(),
          seq: non_neg_integer(),
          messages: [Helyx.Message.t()],
          older: non_neg_integer(),
          turn: turn() | nil,
          model: String.t(),
          permission_mode: Helyx.Session.permission_mode() | nil,
          interaction_mode: Helyx.Session.interaction_mode() | nil,
          queue: %{
            steers: non_neg_integer(),
            follow_ups: non_neg_integer(),
            running: non_neg_integer(),
            held: non_neg_integer(),
            waiting: non_neg_integer()
          },
          persisting: boolean(),
          usage: Helyx.Session.Totals.t(),
          context: Helyx.Session.Totals.context() | nil,
          asks: [ask()],
          activated: [String.t()]
        }
end
