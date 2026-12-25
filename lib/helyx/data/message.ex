defmodule Helyx.Message do
  @moduledoc """
  One message in a conversation: from the user, from the assistant, or a tool
  result. Content is a list of blocks. The shape is provider neutral and
  follows ADR 0001 and ADR 0016; the field names are those stored in
  `Helyx.Store` (`docs/features/coding-agent.md`).

  A tool result links to its call with `tool_call_id` and `tool_name`, flags
  a failed call with `is_error`, and holds the UI blocks for the clients in
  `ui_blocks`, never for the model (`docs/features/ui-blocks.md`).

  Core sets `id` on every message that joins a session, and `origin` on
  every user message: `%{kind: :user | :background | :product | :hook, id:
  id}` (`docs/features/message-identity.md`). A message that a provider builds
  for its own wire has neither.

  The module also defines the rules of the values in a message and in a
  turn: the stop reason set, the resume id, and the JSON round trip.
  It does not check input; its callers are the boundaries.
  """

  defmodule Text do
    @moduledoc "A text content block."
    @enforce_keys [:text]
    defstruct [:text]
    @type t :: %__MODULE__{text: String.t()}
  end

  defmodule Thinking do
    @moduledoc "A thinking block."
    @enforce_keys [:thinking]
    defstruct [:thinking]
    @type t :: %__MODULE__{thinking: String.t()}
  end

  defmodule ToolCall do
    @moduledoc "A tool call block. `arguments` is the decoded argument map."
    @enforce_keys [:id, :name, :arguments]
    defstruct [:id, :name, :arguments]
    @type t :: %__MODULE__{id: String.t(), name: String.t(), arguments: map()}
  end

  @enforce_keys [:role, :content]
  defstruct [
    :role,
    :content,
    :id,
    :origin,
    :model,
    :stop_reason,
    :tool_call_id,
    :tool_name,
    :usage,
    is_error: false,
    ui_blocks: []
  ]

  @type block :: Text.t() | Thinking.t() | ToolCall.t()
  @type role :: :user | :assistant | :tool_result
  @typedoc "Who made a user message (`origin?/1`)."
  @type origin :: %{
          kind: :user | :background | :product | :hook,
          id: String.t() | nil
        }
  @typedoc "A stream event that `add_block/2` adds to assistant content."
  @type block_event ::
          {:text_delta, String.t()} | {:thinking_delta, String.t()} | {:tool_call, ToolCall.t()}
  @type t :: %__MODULE__{
          role: role(),
          content: [block()],
          id: String.t() | nil,
          origin: origin() | nil,
          model: String.t() | nil,
          stop_reason: stop_reason() | nil,
          tool_call_id: String.t() | nil,
          tool_name: String.t() | nil,
          is_error: boolean(),
          usage: Helyx.Usage.t() | nil,
          ui_blocks: [Helyx.UIBlock.t()]
        }

  @doc "Builds a user message with one text block."
  @spec user(String.t()) :: t()
  def user(text) when is_binary(text), do: %__MODULE__{role: :user, content: [%Text{text: text}]}

  @doc "Builds a user message of the session with a new id and `origin`."
  @spec user(String.t(), origin()) :: t()
  def user(text, origin),
    do: %{user(text) | id: Helyx.Session.Id.new(), origin: origin}

  @doc """
  Builds the tool result message for a call from `{:ok, text}` or
  `{:error, text}`. The text is valid UTF-8 of at most `max_result_bytes/0`
  bytes (`cut_result/1`).
  """
  @spec tool_result(ToolCall.t(), {:ok, String.t()} | {:error, String.t()}) :: t()
  def tool_result(%ToolCall{} = call, {:ok, text}), do: tool_result(call, text, false)
  def tool_result(%ToolCall{} = call, {:error, text}), do: tool_result(call, text, true)

  defp tool_result(%ToolCall{id: id, name: name}, text, is_error) when is_binary(text) do
    %__MODULE__{
      role: :tool_result,
      tool_call_id: id,
      tool_name: name,
      is_error: is_error,
      content: [%Text{text: text}]
    }
  end

  # Closed set encoded by Store; :aborted and :error are set only by the session on partial turns.
  # Unknown values decode as nil for forward compatibility.
  @stop_reasons [:end_turn, :tool_use, :max_tokens, :refused, :aborted, :error]

  @resume_id_max_bytes 256

  @typedoc "A stop reason of a message end, one of `stop_reasons/0`."
  @type stop_reason ::
          unquote(@stop_reasons |> Enum.reverse() |> Enum.reduce(&{:|, [], [&1, &2]}))

  @doc "The stop reasons of a message end: the closed set of `t:stop_reason/0`."
  @spec stop_reasons() :: [stop_reason()]
  def stop_reasons, do: @stop_reasons

  @doc """
  Whether `id` is a valid resume id: valid UTF-8 of 1 to
  #{@resume_id_max_bytes} bytes. The session checks an id from a provider
  with it before the id is written, and a resume does not use the id of an
  entry that fails it.
  """
  @spec resume_id?(term()) :: boolean()
  def resume_id?(id), do: text_id?(id, @resume_id_max_bytes)

  @origin_id_max_bytes 256

  @doc """
  Whether `origin` is a valid origin of a new user message: `:user` with a
  nil id, or `:background`, `:product`, or `:hook` with an id of valid
  UTF-8 of 1 to #{@origin_id_max_bytes} bytes. The session API admits only `:product`
  from product code; `Helyx.Store` checks a stored origin with it.
  """
  @spec origin?(term()) :: boolean()
  def origin?(%{kind: :user, id: nil} = origin) when map_size(origin) == 2, do: true

  def origin?(%{kind: kind, id: id} = origin)
      when kind in [:background, :product, :hook] and map_size(origin) == 2,
      do: text_id?(id, @origin_id_max_bytes)

  def origin?(_origin), do: false

  @doc """
  The origin of the continue message of the hook plugin `module`: the kind
  `:hook` with the name of the module (`docs/features/before-settle.md`).
  """
  @spec hook_origin(module()) :: origin()
  def hook_origin(module), do: %{kind: :hook, id: inspect(module)}

  @doc """
  Whether `id` is a valid approval id of a provider (ADR 0013 §4): valid
  UTF-8 of 1 to #{@origin_id_max_bytes} bytes, the bound of an origin id.
  """
  @spec approval_id?(term()) :: boolean()
  def approval_id?(id), do: text_id?(id, @origin_id_max_bytes)

  defp text_id?(id, max), do: is_binary(id) and byte_size(id) in 1..max and String.valid?(id)

  @doc """
  The byte size of the JSON encode of the value, or `:error` for a value
  that does not round-trip through JSON in `Helyx.Store`:
  text that is not valid UTF-8, or a term JSON cannot encode, such as a
  tuple, a pid, or a non-string, non-atom map key.
  """
  @spec encoded_size(term()) :: {:ok, non_neg_integer()} | :error
  def encoded_size(value) do
    {:ok, byte_size(JSON.encode!(value))}
  rescue
    _ -> :error
  end

  @max_result_bytes 65_536
  @cut_marker "\n[… cut …]\n"

  @doc "The byte limit of a tool result text, notice included (`cut_result/1`)."
  @spec max_result_bytes() :: pos_integer()
  def max_result_bytes, do: @max_result_bytes

  @doc """
  Bounds the text of a tool result. Each invalid UTF-8 sequence becomes
  U+FFFD, which can make the text up to three times larger. Then a text over
  #{@max_result_bytes} bytes becomes a notice line
  `[cut to <kept> of <total> bytes, start and end kept]`, its head, a marker
  line `[… cut …]`, and its tail, where `total` is the size after the
  repair. The head and the tail each get half of the room, cut on a
  character boundary. The whole result is at most #{@max_result_bytes}
  bytes and valid UTF-8, so a second cut does not change it. The session
  applies it at each boundary of tool text. A valid text within the limit
  is returned without a copy.
  """
  @spec cut_result(binary()) :: String.t()
  def cut_result(text) do
    text = if String.valid?(text), do: text, else: String.replace_invalid(text)
    cut(text)
  end

  defp cut(text) when byte_size(text) <= @max_result_bytes, do: text

  defp cut(text) do
    total = byte_size(text)
    # Use @max_result_bytes in notice sizing as an upper bound on kept-digit width.
    room =
      @max_result_bytes - byte_size(notice(@max_result_bytes, total)) -
        byte_size(@cut_marker)

    # Input is valid UTF-8, so replace_invalid only strips a split boundary rune.
    head_room = div(room, 2)
    tail_room = room - head_room
    head = text |> binary_part(0, head_room) |> String.replace_invalid("")
    tail = text |> binary_part(total - tail_room, tail_room) |> String.replace_invalid("")
    kept = byte_size(head) + byte_size(tail)
    # Exact-sized binary avoids retaining spare append capacity in stored results.
    IO.iodata_to_binary([notice(kept, total), head, @cut_marker, tail])
  end

  defp notice(kept, total), do: "[cut to #{kept} of #{total} bytes, start and end kept]\n"

  @doc """
  Adds a stream delta to a reversed block list, newest first. Consecutive
  deltas of one kind extend the head block. The session and every client
  build assistant content with this, so the delta vocabulary lives in one
  place.
  """
  @spec add_block([block()], block_event()) :: [block()]
  def add_block([%Text{text: t} = b | rest], {:text_delta, d}), do: [%{b | text: t <> d} | rest]
  def add_block(blocks, {:text_delta, d}), do: [%Text{text: d} | blocks]

  def add_block([%Thinking{thinking: t} = b | rest], {:thinking_delta, d}),
    do: [%{b | thinking: t <> d} | rest]

  def add_block(blocks, {:thinking_delta, d}), do: [%Thinking{thinking: d} | blocks]
  def add_block(blocks, {:tool_call, %ToolCall{} = call}), do: [call | blocks]

  @doc "Concatenates the text blocks of a message. Other blocks are skipped."
  @spec text(t()) :: String.t()
  def text(%__MODULE__{content: content}) do
    for %Text{text: text} <- content, into: "", do: text
  end

  @doc """
  The bytes of the text, the thinking, and the name and JSON arguments of
  the tool calls of `message`. The context estimate counts this way.
  """
  @spec bytes(t()) :: non_neg_integer()
  def bytes(%__MODULE__{content: content}), do: Enum.sum_by(content, &block_bytes/1)

  defp block_bytes(%Text{text: text}), do: byte_size(text)
  defp block_bytes(%Thinking{thinking: thinking}), do: byte_size(thinking)

  defp block_bytes(%ToolCall{name: name, arguments: arguments}),
    do: byte_size(name) + byte_size(JSON.encode!(arguments))
end
