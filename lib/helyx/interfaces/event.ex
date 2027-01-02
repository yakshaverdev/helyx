defmodule Helyx.Event do
  @moduledoc """
  A fact emitted by a session. Clients render from events and hold no other
  session state. Every event carries `session_id`, `instance_id`, `turn_id`,
  and a `seq` that increments by one within an instance; reconnecting clients
  drop events from another instance or at or below their snapshot's `seq`
  (`docs/wire-protocol.md`).

  Types and their `data`:

    * `:turn_start` – `%{origin: :provider | :compaction}`, absent for a user turn
    * `:message_start` – `%{message: Helyx.Message.t()}`, may be partial
    * `:message_update` – `%{text_delta: binary}`, `%{thinking_delta: binary}`, or `%{tool_call: Helyx.Message.ToolCall.t()}`
    * `:message_end` – `%{message: Helyx.Message.t()}`, with `error: String.t() | :aborted` on a failed or aborted turn
    * `:tool_execution_update` – `%{call_id: String.t(), tool: String.t()}` with optional `execution_id: String.t()`, `parent_call_id: String.t()`, `parent_execution_id: String.t()`, `text: String.t()`, and `ui_blocks: [Helyx.UIBlock.t()]`; ephemeral, never persisted or sent to the model
    * `:tool_execution_end` – `%{message: Helyx.Message.t()}`, the tool result message (carries `execution_id`)
    * `:turn_suspended` – `%{reason: :tool | :ask, count: pos_integer(), calls: [map()]}` when a turn durably suspends mid-turn awaiting external results or durable asks (never includes secret delivery tokens)
    * `:turn_end` – `%{outcome: :done | :aborted}`, or `%{outcome: :error, error: String.t()}`; once per turn
    * `:queue_update` – `%{steers: _, follow_ups: _, running: _, held: _, waiting: _}` counts;
      between turns it follows the drain, reflecting the next turn's queue
    * `:queue_dropped` – `%{messages: [Helyx.Message.t()]}`
    * `:model_change` – `%{model: String.t()}`; `turn_id` is `nil`
    * `:tools_change` – `%{activated: [String.t()]}`, activated deferred tool names in drop order
    * `:resume_id` – `%{provider: String.t(), resume_id: String.t(), lost: boolean, cut: non_neg_integer}`;
      `lost` is `true` when the provider lost its own session
    * `:steer_unconfirmed` – `%{message: Helyx.Message.t()}`
    * `:compaction` – `%{trigger: :manual | :auto, tokens_before: non_neg_integer | nil, tokens_after: non_neg_integer | nil}`
    * `:notice` – `%{text: String.t()}`, not stored in the transcript
    * `:ask` – `%{ask_id: String.t(), call_id: String.t(), tool: String.t(), request: map}` with optional `execution_id: String.t()`
    * `:ask_end` – `%{ask_id: String.t(), outcome: :answered | :ended}`

  On a failed turn, `error` is human-readable valid UTF-8 of at most 4,000
  bytes; Core logs the underlying reason.
  """

  @enforce_keys [:type, :session_id, :instance_id, :turn_id, :seq, :data]
  defstruct [:type, :session_id, :instance_id, :turn_id, :seq, :data]

  @type type ::
          :turn_start
          | :turn_suspended
          | :turn_end
          | :message_start
          | :message_update
          | :message_end
          | :tool_execution_update
          | :tool_execution_end
          | :queue_update
          | :queue_dropped
          | :model_change
          | :tools_change
          | :resume_id
          | :steer_unconfirmed
          | :compaction
          | :notice
          | :ask
          | :ask_end

  @types [
    :turn_start,
    :turn_suspended,
    :turn_end,
    :message_start,
    :message_update,
    :message_end,
    :tool_execution_update,
    :tool_execution_end,
    :queue_update,
    :queue_dropped,
    :model_change,
    :tools_change,
    :resume_id,
    :steer_unconfirmed,
    :compaction,
    :notice,
    :ask,
    :ask_end
  ]

  @doc """
  Every event type. A name outside this list is refused by
  `Helyx.Sessions.watch/2`.
  """
  @spec types() :: [type()]
  def types, do: @types

  @type t :: %__MODULE__{
          type: type(),
          session_id: String.t(),
          instance_id: String.t(),
          turn_id: String.t() | nil,
          seq: pos_integer(),
          data: map()
        }
end
