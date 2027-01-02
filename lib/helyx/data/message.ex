defmodule Helyx.Message do
  @moduledoc """
  One provider-neutral conversation message: user, assistant, or tool result,
  holding a list of content blocks. Field names match those stored in
  `Helyx.Store`.

  A tool result links to its call via `tool_call_id` and `tool_name`, carries
  Core's durable `execution_id` for crash recovery and deduplication, marks
  failures with `is_error`, and carries client-only `ui_blocks` that are never
  sent to the model.

  Core sets `id` on every message added to a session and `origin` on every user
  message (`%{kind: :user | :background | :product | :hook, id: id}`). Messages
  built by a provider for its own wire carry neither.

  Also defines message value rules: stop reasons, resume/origin/approval id
  validation, tool result truncation, and JSON round-trip sizing.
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

  defmodule Data do
    @moduledoc """
    A bounded structured JSON data block with optional stable identity and
    revision. Never silently truncated; oversized payloads become explicit
    omission notices.
    """
    @enforce_keys [:data]
    defstruct [:data, :id, :revision, content_type: "application/json"]

    @type t :: %__MODULE__{
            data: term(),
            content_type: String.t(),
            id: String.t() | nil,
            revision: String.t() | nil
          }
  end

  defmodule Image do
    @moduledoc """
    A bounded inline raster image block (`image/png`, `image/jpeg`,
    `image/webp`, `image/gif`) carrying base64-encoded bytes, decoded byte
    size, and optional identity, revision, and alt text.
    """
    @enforce_keys [:content_type, :data]
    defstruct [:content_type, :data, :size, :id, :revision, :alt]

    @type t :: %__MODULE__{
            content_type: String.t(),
            data: String.t(),
            size: pos_integer() | nil,
            id: String.t() | nil,
            revision: String.t() | nil,
            alt: String.t() | nil
          }
  end

  defmodule FileRef do
    @moduledoc """
    A portable reference to an external file, blob, or artifact with content
    type, optional byte size, stable identity, revision, and display name.
    Carries no inline binary payload so repeated references do not bloat the
    transcript or event stream.
    """
    @enforce_keys [:id, :content_type]
    defstruct [:id, :content_type, :size, :revision, :name]

    @type t :: %__MODULE__{
            id: String.t(),
            content_type: String.t(),
            size: non_neg_integer() | nil,
            revision: String.t() | nil,
            name: String.t() | nil
          }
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
    :execution_id,
    :usage,
    is_error: false,
    ui_blocks: []
  ]

  @type content_block :: Text.t() | Data.t() | Image.t() | FileRef.t()
  @type block :: content_block() | Thinking.t() | ToolCall.t()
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
          execution_id: String.t() | nil,
          is_error: boolean(),
          usage: Helyx.Usage.t() | nil,
          ui_blocks: [Helyx.UIBlock.t()]
        }

  @doc "Builds a user message from a text string or a non-empty list of content blocks."
  @spec user(String.t() | [content_block()]) :: t()
  def user(text) when is_binary(text), do: %__MODULE__{role: :user, content: [%Text{text: text}]}

  def user([_ | _] = blocks), do: %__MODULE__{role: :user, content: blocks}

  @doc "Builds a user message of the session with a new id and `origin`."
  @spec user(String.t() | [content_block()], origin()) :: t()
  def user(content, origin),
    do: %{user(content) | id: Helyx.Session.Id.new(), origin: origin}

  @doc """
  Builds the tool result message for a call from `{:ok | :error, text}` or
  `{:ok | :error, blocks}`. Text is valid UTF-8 of at most `max_result_bytes/0`
  bytes (`cut_result/1`).
  """
  @spec tool_result(
          ToolCall.t(),
          {:ok | :error, String.t() | [content_block()]}
        ) :: t()
  def tool_result(%ToolCall{} = call, {:ok, content}), do: tool_result(call, content, false)
  def tool_result(%ToolCall{} = call, {:error, content}), do: tool_result(call, content, true)

  defp tool_result(%ToolCall{id: id, name: name}, text, is_error) when is_binary(text) do
    %__MODULE__{
      role: :tool_result,
      tool_call_id: id,
      tool_name: name,
      is_error: is_error,
      content: [%Text{text: text}]
    }
  end

  defp tool_result(%ToolCall{id: id, name: name}, [_ | _] = blocks, is_error) do
    %__MODULE__{
      role: :tool_result,
      tool_call_id: id,
      tool_name: name,
      is_error: is_error,
      content: blocks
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
  `:hook` with the name of the module.
  """
  @spec hook_origin(module()) :: origin()
  def hook_origin(module), do: %{kind: :hook, id: inspect(module)}

  @doc """
  Whether `id` is a valid Core tool execution id: valid UTF-8 of 1 to 64 bytes
  with no NUL byte.
  """
  @spec execution_id?(term()) :: boolean()
  def execution_id?(id),
    do:
      is_binary(id) and byte_size(id) in 1..64 and String.valid?(id) and
        not String.contains?(id, <<0>>)

  @doc """
  Whether `id` is a valid approval id of a provider: valid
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
  Renders all content blocks of a message into plain text, preserving lossless
  JSON for `Data` blocks and explicit notices for `Image` and `FileRef` blocks.
  """
  @spec render_text(t()) :: String.t()
  def render_text(%__MODULE__{content: content}), do: Helyx.Message.Content.render_blocks(content)

  @doc """
  The context-estimate byte weight of a message's content blocks. Inline images
  contribute a fixed token-equivalent weight (4 KiB) so raw base64 bytes do not
  falsely trigger compaction while wire and store bounds still cap raw payload.
  """
  @spec bytes(t()) :: non_neg_integer()
  def bytes(%__MODULE__{content: content}), do: Enum.sum_by(content, &block_bytes/1)

  @image_context_bytes 4_096

  defp block_bytes(%Text{text: text}), do: byte_size(text)
  defp block_bytes(%Thinking{thinking: thinking}), do: byte_size(thinking)

  defp block_bytes(%ToolCall{name: name, arguments: arguments}),
    do: byte_size(name) + byte_size(JSON.encode!(arguments))

  defp block_bytes(%Data{data: data, content_type: ct, id: id, revision: rev}) do
    byte_size(ct) + byte_size(id || "") + byte_size(rev || "") + byte_size(JSON.encode!(data))
  end

  defp block_bytes(%Image{}), do: @image_context_bytes

  defp block_bytes(%FileRef{id: id, content_type: ct, revision: rev, name: name}) do
    byte_size(id) + byte_size(ct) + byte_size(rev || "") + byte_size(name || "")
  end
end
