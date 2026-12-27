defmodule Helyx.Summary do
  @moduledoc """
  Summary of the older part of a transcript: its text, the id of the first
  message kept after it, and the token estimate before compaction. The session
  stores the latest summary and passes it to `Helyx.Compaction` in
  `opts[:summary]`.
  """

  @max_bytes 65_536

  @enforce_keys [:text, :first_kept_id, :tokens_before]
  defstruct [:text, :first_kept_id, :tokens_before]

  @type t :: %__MODULE__{
          text: String.t(),
          first_kept_id: String.t(),
          tokens_before: non_neg_integer()
        }

  @doc "The most bytes of a summary text: #{@max_bytes}."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  The messages that the model context keeps after `summary`: from its
  first kept message on. All of them with no summary, and when no message
  has that id: then none that the summary does not cover is lost.
  """
  @spec kept([Helyx.Message.t()], t() | nil) :: [Helyx.Message.t()]
  def kept(messages, nil), do: messages

  def kept(messages, %__MODULE__{first_kept_id: id}) do
    case Enum.drop_while(messages, &(&1.id != id)) do
      [] -> messages
      kept -> kept
    end
  end

  defmodule Plan do
    @moduledoc """
    Summary plan requested by a Compaction plugin: the context for the summary
    call, the id of the first message to keep, and the current token estimate.
    Core validates it at the boundary.
    """

    @enforce_keys [:context, :first_kept_id, :tokens_before]
    defstruct [:context, :first_kept_id, :tokens_before]

    @type t :: %__MODULE__{
            context: Helyx.Context.t(),
            first_kept_id: String.t(),
            tokens_before: non_neg_integer()
          }
  end
end
