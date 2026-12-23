defmodule Helyx.Session.Turn do
  @moduledoc false

  alias Helyx.{Message, ModelRef}

  @enforce_keys [:id, :model, :provider]
  defstruct [
    :id,
    :last_user_id,
    :model,
    :provider,
    :tool_modes,
    :work_limits,
    :partial,
    :message_id,
    :context,
    :prepare,
    :compact,
    :start,
    :started_ms,
    :recall,
    :inactivity,
    grants: MapSet.new(),
    modes: %{permission_mode: :full_access, interaction_mode: :default, effort: nil},
    recall_failed: false,
    bytes: 0,
    blocks: 0,
    tool_queue: %Helyx.Session.ToolQueue{},
    approval_chains: %Helyx.Session.ApprovalChains{},
    owners: %{},
    asks: [],
    askers: %{},
    ui_blocks: [],
    held_results: %{},
    helyx_calls: %{},
    helyx_calls_refused: false
  ]

  @type t :: %__MODULE__{
          id: String.t(),
          last_user_id: String.t() | nil,
          model: ModelRef.t(),
          provider: module(),
          modes: %{
            permission_mode: Helyx.Session.permission_mode(),
            interaction_mode: Helyx.Session.interaction_mode(),
            effort: String.t() | nil
          },
          tool_modes:
            %{
              permission_mode: Helyx.Session.permission_mode(),
              interaction_mode: Helyx.Session.interaction_mode(),
              effort: String.t() | nil
            }
            | nil,
          work_limits: Helyx.Session.Limits.t() | nil,
          grants: MapSet.t(String.t() | :provider),
          partial: [Message.block()] | nil,
          message_id: String.t() | nil,
          context: Helyx.Context.t() | nil,
          prepare: {reference(), pid(), [Message.t()]} | nil,
          compact: String.t() | :reported | nil,
          start: non_neg_integer() | nil,
          started_ms: integer() | nil,
          recall: Message.t() | nil,
          inactivity: reference() | nil,
          recall_failed: boolean(),
          bytes: non_neg_integer(),
          blocks: non_neg_integer(),
          tool_queue: Helyx.Session.ToolQueue.t(),
          approval_chains: Helyx.Session.ApprovalChains.t(),
          owners: %{String.t() => :tool | :approval},
          asks: [{String.t(), GenServer.from(), Helyx.Session.Snapshot.ask(), pid()}],
          askers: %{pid() => {reference(), {:tool | :hook, String.t()}}},
          ui_blocks: [Helyx.Session.Server.UIBlocks.entry()],
          held_results: %{String.t() => [Helyx.UIBlock.t()]},
          helyx_calls: %{String.t() => true},
          helyx_calls_refused: boolean()
        }

  @max_message_bytes 8 * 1_048_576

  # Bounds block count so alternating 1-byte deltas cannot produce millions of blocks.
  @max_message_blocks 1_024

  @spec max_message_bytes() :: pos_integer()
  def max_message_bytes, do: @max_message_bytes

  @spec max_message_blocks() :: pos_integer()
  def max_message_blocks, do: @max_message_blocks

  @spec add_block(t(), Message.block_event(), non_neg_integer()) ::
          {:ok, t()}
          | {:error, {:message_too_large | :too_many_blocks, pos_integer(), pos_integer()}}
  def add_block(%__MODULE__{} = turn, event, size) do
    bytes = turn.bytes + size

    if bytes > @max_message_bytes do
      {:error, {:message_too_large, bytes, @max_message_bytes}}
    else
      old = turn.partial
      partial = Message.add_block(old, event)
      # O(1): a new block prepends onto old; a merged delta replaces the head on old's tail.
      blocks = if match?([_ | ^old], partial), do: turn.blocks + 1, else: turn.blocks

      if blocks > @max_message_blocks,
        do: {:error, {:too_many_blocks, blocks, @max_message_blocks}},
        else: {:ok, %{turn | partial: partial, bytes: bytes, blocks: blocks}}
    end
  end

  @spec close_partial(t()) :: t()
  def close_partial(%__MODULE__{} = turn),
    do: %{turn | partial: nil, message_id: nil, bytes: 0, blocks: 0}

  @spec assistant_message(t(), keyword()) :: Message.t()
  def assistant_message(%__MODULE__{partial: partial, model: model} = turn, fields) do
    struct!(
      %Message{
        role: :assistant,
        id: turn.message_id,
        content: Enum.reverse(partial),
        model: ModelRef.to_string(model)
      },
      fields
    )
  end

  @spec new(keyword()) :: t()
  def new(fields), do: struct!(__MODULE__, fields)

  @spec open(t(), non_neg_integer()) :: t()
  def open(%__MODULE__{} = turn, transcript_length),
    do: %{turn | start: transcript_length, started_ms: System.monotonic_time(:millisecond)}

  @spec elapsed_ms(integer()) :: non_neg_integer()
  def elapsed_ms(started_ms), do: System.monotonic_time(:millisecond) - started_ms

  @spec snapshot(t()) :: Helyx.Session.Snapshot.turn()
  def snapshot(%__MODULE__{} = turn) do
    partial = if turn.partial, do: assistant_message(turn, [])
    %{id: turn.id, partial: partial, elapsed_ms: elapsed_ms(turn.started_ms)}
  end
end
