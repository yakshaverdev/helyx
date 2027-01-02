defmodule Helyx.Session.Suspension do
  @moduledoc false
  # Durable mid-turn suspension state persisted in `Helyx.Store` as `"suspension"`
  # entries. Keeps parked tool calls (awaiting `Session.deliver_result/3` or
  # `Session.answer/3`) and durable `before_tool` approval asks (awaiting
  # `Session.answer/3`) across `IdleStop` unloads and server restarts without
  # holding live Tasks or provider processes in RAM.

  alias Helyx.{Message, ModelRef}
  alias Helyx.Message.Content
  alias Helyx.Session.{Ask, Id}

  @max_token_bytes 128
  @max_metadata_bytes 16_384
  @max_ttl_ms 30 * 86_400_000
  @max_items 64

  defmodule Item do
    @moduledoc false
    @enforce_keys [:kind, :call_id, :tool, :execution_id, :message_id, :position]
    defstruct [
      :kind,
      :call_id,
      :tool,
      :execution_id,
      :message_id,
      :position,
      :token,
      :ask_id,
      :request,
      :hook,
      :expires_at,
      arguments: %{},
      metadata: %{}
    ]

    @type kind :: :tool | :approval_ask
    @type t :: %__MODULE__{
            kind: kind(),
            call_id: String.t(),
            tool: String.t(),
            arguments: map(),
            execution_id: String.t(),
            message_id: String.t(),
            position: non_neg_integer(),
            token: String.t() | nil,
            metadata: map(),
            ask_id: String.t() | nil,
            request: map() | nil,
            hook: String.t() | nil,
            expires_at: integer() | nil
          }
  end

  @enforce_keys [:turn_id, :message_id, :model, :modes, :start]
  defstruct [
    :turn_id,
    :message_id,
    :model,
    :modes,
    :start,
    :timer,
    items: [],
    resolving: %{}
  ]

  @type t :: %__MODULE__{
          turn_id: String.t(),
          message_id: String.t(),
          model: ModelRef.t(),
          modes: map(),
          start: non_neg_integer(),
          items: [Item.t()],
          resolving: %{String.t() => Item.t()},
          timer: reference() | nil
        }

  @spec max_token_bytes() :: pos_integer()
  def max_token_bytes, do: @max_token_bytes

  @spec max_metadata_bytes() :: pos_integer()
  def max_metadata_bytes, do: @max_metadata_bytes

  @spec max_ttl_ms() :: pos_integer()
  def max_ttl_ms, do: @max_ttl_ms

  @spec max_items() :: pos_integer()
  def max_items, do: @max_items

  @doc "Validates a tool's `{:suspend, token, metadata}` or `{:suspend, token, metadata, opts}` return."
  @spec validate_tool_suspend(term(), term(), keyword()) ::
          {:ok,
           %{token: String.t(), metadata: map(), ttl_ms: pos_integer() | nil, ask: map() | nil}}
          | :error
  def validate_tool_suspend(token, metadata, opts \\ [])

  def validate_tool_suspend(token, metadata, opts) when is_list(opts) do
    with true <- valid_token?(token),
         true <- valid_metadata?(metadata),
         {:ok, ttl_ms} <- validate_ttl(opts[:ttl_ms]),
         {:ok, ask} <- validate_optional_ask(opts[:ask]),
         true <- Enum.all?(Keyword.keys(opts), &(&1 in [:ttl_ms, :ask])) do
      {:ok, %{token: token, metadata: metadata, ttl_ms: ttl_ms, ask: ask}}
    else
      _other -> :error
    end
  end

  def validate_tool_suspend(_token, _metadata, _opts), do: :error

  @doc "Validates a `before_tool` hook's `{:suspend, request}` or `{:suspend, request, opts}` return."
  @spec validate_hook_suspend(term(), keyword()) ::
          {:ok, %{request: map(), ttl_ms: pos_integer() | nil}} | :error
  def validate_hook_suspend(request, opts \\ [])

  def validate_hook_suspend(request, opts) when is_list(opts) do
    with :ok <- Ask.check_request(request),
         {:ok, ttl_ms} <- validate_ttl(opts[:ttl_ms]),
         true <- Enum.all?(Keyword.keys(opts), &(&1 == :ttl_ms)) do
      {:ok, %{request: request, ttl_ms: ttl_ms}}
    else
      _other -> :error
    end
  end

  def validate_hook_suspend(_request, _opts), do: :error

  @doc "Validates and normalizes a result delivered to `Helyx.Session.deliver_result/3`."
  @spec validate_delivery_result(term()) ::
          {:ok,
           {:ok | :error, String.t() | [Message.content_block()]}
           | {:ok | :error, String.t() | [Message.content_block()], [Helyx.UIBlock.t()]}}
          | {:error, :invalid_result}
  def validate_delivery_result({status, text}) when status in [:ok, :error] and is_binary(text) do
    if String.valid?(text),
      do: {:ok, {status, Message.cut_result(text)}},
      else: {:error, :invalid_result}
  end

  def validate_delivery_result({status, blocks})
      when status in [:ok, :error] and is_list(blocks) do
    case Content.normalize_tool_blocks(blocks) do
      {:ok, normalized} -> {:ok, {status, normalized}}
      :error -> {:error, :invalid_result}
    end
  end

  def validate_delivery_result({status, content, ui_blocks}) when status in [:ok, :error] do
    with {:ok, {^status, normalized}} <- validate_delivery_result({status, content}),
         {:ok, checked_blocks} <- Helyx.UIBlock.check_list(ui_blocks) do
      if checked_blocks == [],
        do: {:ok, {status, normalized}},
        else: {:ok, {status, normalized, checked_blocks}}
    else
      _other -> {:error, :invalid_result}
    end
  end

  def validate_delivery_result(_other), do: {:error, :invalid_result}

  @spec valid_token?(term()) :: boolean()
  def valid_token?(token) when is_binary(token) do
    size = byte_size(token)
    size >= 1 and size <= @max_token_bytes and String.valid?(token) and not has_control?(token)
  end

  def valid_token?(_token), do: false

  @spec expires_at(pos_integer() | nil, integer()) :: integer() | nil
  def expires_at(nil, _now_ms), do: nil
  def expires_at(ttl_ms, now_ms) when is_integer(ttl_ms) and ttl_ms > 0, do: now_ms + ttl_ms

  @spec asks(t() | nil) :: [Helyx.Session.Snapshot.ask()]
  def asks(nil), do: []

  def asks(%__MODULE__{items: items, resolving: resolving}) do
    for %Item{ask_id: ask_id, call_id: call_id} = item <- items,
        is_binary(ask_id),
        not is_map_key(resolving, call_id),
        do: item_ask(item)
  end

  @spec item_ask(Item.t()) :: Helyx.Session.Snapshot.ask()
  def item_ask(%Item{
        ask_id: ask_id,
        call_id: call_id,
        tool: tool,
        request: request,
        execution_id: exec_id
      }) do
    base = %{ask_id: ask_id, call_id: call_id, tool: tool, request: request}
    if is_binary(exec_id), do: Map.put(base, :execution_id, exec_id), else: base
  end

  @spec suspended_slots(t() | nil) :: MapSet.t({String.t(), non_neg_integer()})
  def suspended_slots(nil), do: MapSet.new()

  def suspended_slots(%__MODULE__{items: items}) do
    MapSet.new(items, fn %Item{message_id: msg_id, position: pos} -> {msg_id, pos} end)
  end

  @spec next_expiry_ms(t(), integer()) :: :none | :expired | pos_integer()
  def next_expiry_ms(%__MODULE__{items: items, resolving: resolving}, now_ms) do
    expiries =
      for %Item{call_id: cid, expires_at: exp} <- items,
          is_integer(exp),
          not is_map_key(resolving, cid),
          do: exp

    case expiries do
      [] ->
        :none

      list ->
        earliest = Enum.min(list)
        if earliest <= now_ms, do: :expired, else: earliest - now_ms
    end
  end

  @spec partition_expired(t(), integer()) :: {[Item.t()], [Item.t()]}
  def partition_expired(%__MODULE__{items: items, resolving: resolving}, now_ms) do
    Enum.split_with(items, fn %Item{call_id: cid, expires_at: exp} ->
      is_integer(exp) and exp <= now_ms and not is_map_key(resolving, cid)
    end)
  end

  @doc "Non-secret payload for `:turn_suspended` events (never exposes delivery tokens)."
  @spec event_data([Item.t()]) :: map()
  def event_data(items) when is_list(items) do
    has_ask? = Enum.any?(items, &is_binary(&1.ask_id))
    has_tool? = Enum.any?(items, &is_nil(&1.ask_id))
    reason = if has_ask? and not has_tool?, do: :ask, else: :tool

    calls =
      Enum.map(items, fn %Item{} = item ->
        %{
          call_id: item.call_id,
          tool: item.tool,
          execution_id: item.execution_id,
          kind: if(is_binary(item.ask_id), do: :ask, else: :tool)
        }
        |> then(&if(item.ask_id, do: Map.put(&1, :ask_id, item.ask_id), else: &1))
        |> then(&if(item.expires_at, do: Map.put(&1, :expires_at, item.expires_at), else: &1))
      end)

    %{reason: reason, count: length(items), calls: calls}
  end

  @spec snapshot_turn(t()) :: Helyx.Session.Snapshot.turn()
  def snapshot_turn(%__MODULE__{turn_id: id}),
    do: %{id: id, partial: nil, elapsed_ms: 0, suspended: true}

  @spec encode_entry(t(), :suspended | :resumed | :cancelled | :expired) :: map()
  def encode_entry(%__MODULE__{} = susp, status)
      when status in [:suspended, :resumed, :cancelled, :expired] do
    %{
      "turn_id" => susp.turn_id,
      "message_id" => susp.message_id,
      "model" => ModelRef.to_string(susp.model),
      "modes" => encode_modes(susp.modes),
      "start" => susp.start,
      "status" => Atom.to_string(status),
      "items" => if(status == :suspended, do: Enum.map(susp.items, &encode_item/1), else: [])
    }
  end

  @spec decode_entry(map()) :: {:ok, {:suspended, t()} | :cleared} | {:error, term()}
  def decode_entry(%{"status" => status, "turn_id" => turn_id})
      when status in ["resumed", "cancelled", "expired"] and is_binary(turn_id) and turn_id != "",
      do: {:ok, :cleared}

  def decode_entry(%{
        "status" => "suspended",
        "turn_id" => turn_id,
        "message_id" => msg_id,
        "model" => model_str,
        "modes" => %{} = modes_map,
        "start" => start,
        "items" => items_raw
      })
      when is_binary(turn_id) and turn_id != "" and is_binary(msg_id) and is_binary(model_str) and
             is_integer(start) and start >= 0 and is_list(items_raw) and items_raw != [] and
             length(items_raw) <= @max_items do
    with true <- Id.valid?(msg_id),
         {:ok, model} <- ModelRef.parse(model_str),
         {:ok, modes} <- decode_modes(modes_map),
         {:ok, items} <- decode_items(items_raw) do
      {:ok,
       {:suspended,
        %__MODULE__{
          turn_id: turn_id,
          message_id: msg_id,
          model: model,
          modes: modes,
          start: start,
          items: items
        }}}
    else
      _other -> {:error, {:invalid_entry, "a suspension entry is not valid"}}
    end
  end

  def decode_entry(_other), do: {:error, {:invalid_entry, "a suspension entry is not valid"}}

  defp encode_modes(modes) do
    %{
      "permission_mode" => Atom.to_string(modes.permission_mode),
      "interaction_mode" => Atom.to_string(modes.interaction_mode),
      "effort" => modes[:effort]
    }
  end

  defp decode_modes(%{"permission_mode" => pm, "interaction_mode" => im} = map) do
    with {:ok, perm} <- decode_permission_mode(pm),
         {:ok, inter} <- decode_interaction_mode(im),
         {:ok, effort} <- decode_optional_string(map["effort"]) do
      {:ok, %{permission_mode: perm, interaction_mode: inter, effort: effort}}
    end
  end

  defp decode_modes(_other), do: :error

  defp decode_permission_mode("supervised"), do: {:ok, :supervised}
  defp decode_permission_mode("auto_accept_edits"), do: {:ok, :auto_accept_edits}
  defp decode_permission_mode("auto"), do: {:ok, :auto}
  defp decode_permission_mode("full_access"), do: {:ok, :full_access}
  defp decode_permission_mode(_other), do: :error

  defp decode_interaction_mode("default"), do: {:ok, :default}
  defp decode_interaction_mode("plan"), do: {:ok, :plan}
  defp decode_interaction_mode(_other), do: :error

  defp encode_item(%Item{} = item) do
    %{
      "kind" => Atom.to_string(item.kind),
      "call_id" => item.call_id,
      "tool" => item.tool,
      "arguments" => item.arguments,
      "execution_id" => item.execution_id,
      "message_id" => item.message_id,
      "position" => item.position,
      "token" => item.token,
      "metadata" => item.metadata,
      "ask_id" => item.ask_id,
      "request" => item.request,
      "hook" => item.hook,
      "expires_at" => item.expires_at
    }
  end

  defp decode_items(raw) do
    Enum.reduce_while(raw, {:ok, []}, fn entry, {:ok, acc} ->
      case decode_item(entry) do
        {:ok, item} -> {:cont, {:ok, [item | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      :error -> :error
    end
  end

  defp decode_item(
         %{
           "kind" => kind_str,
           "call_id" => call_id,
           "tool" => tool,
           "arguments" => %{} = args,
           "execution_id" => exec_id,
           "message_id" => msg_id,
           "position" => pos
         } = map
       )
       when is_binary(call_id) and call_id != "" and is_binary(tool) and tool != "" and
              is_binary(msg_id) and is_integer(pos) and pos >= 0 do
    with {:ok, kind} <- decode_kind(kind_str),
         true <- Message.execution_id?(exec_id),
         true <- Id.valid?(msg_id),
         {:ok, token} <- decode_item_token(kind, map["token"]),
         {:ok, metadata} <- decode_metadata(map["metadata"]),
         {:ok, ask_id, request} <- decode_item_ask(kind, map["ask_id"], map["request"]),
         {:ok, hook} <- decode_item_hook(kind, map["hook"]),
         {:ok, expires_at} <- decode_optional_int(map["expires_at"]) do
      {:ok,
       %Item{
         kind: kind,
         call_id: call_id,
         tool: tool,
         arguments: args,
         execution_id: exec_id,
         message_id: msg_id,
         position: pos,
         token: token,
         metadata: metadata,
         ask_id: ask_id,
         request: request,
         hook: hook,
         expires_at: expires_at
       }}
    else
      _other -> :error
    end
  end

  defp decode_item(_other), do: :error

  defp decode_kind("tool"), do: {:ok, :tool}
  defp decode_kind("approval_ask"), do: {:ok, :approval_ask}
  defp decode_kind(_other), do: :error

  defp decode_item_token(:tool, token),
    do: if(valid_token?(token), do: {:ok, token}, else: :error)

  defp decode_item_token(:approval_ask, nil), do: {:ok, nil}
  defp decode_item_token(_kind, _other), do: :error

  defp decode_metadata(nil), do: {:ok, %{}}
  defp decode_metadata(%{} = map), do: if(valid_metadata?(map), do: {:ok, map}, else: :error)
  defp decode_metadata(_other), do: :error

  defp decode_item_ask(:approval_ask, ask_id, request)
       when is_binary(ask_id) and ask_id != "" and is_map(request) do
    if Ask.check_request(request) == :ok, do: {:ok, ask_id, request}, else: :error
  end

  defp decode_item_ask(:tool, nil, nil), do: {:ok, nil, nil}

  defp decode_item_ask(:tool, ask_id, request)
       when is_binary(ask_id) and ask_id != "" and is_map(request) do
    if Ask.check_request(request) == :ok, do: {:ok, ask_id, request}, else: :error
  end

  defp decode_item_ask(_kind, _ask_id, _request), do: :error

  defp decode_item_hook(:approval_ask, hook) when is_binary(hook) and hook != "", do: {:ok, hook}
  defp decode_item_hook(:tool, nil), do: {:ok, nil}
  defp decode_item_hook(_kind, _other), do: :error

  defp decode_optional_string(nil), do: {:ok, nil}
  defp decode_optional_string(v) when is_binary(v), do: {:ok, v}
  defp decode_optional_string(_other), do: :error

  defp decode_optional_int(nil), do: {:ok, nil}
  defp decode_optional_int(v) when is_integer(v), do: {:ok, v}
  defp decode_optional_int(_other), do: :error

  defp validate_ttl(nil), do: {:ok, nil}
  defp validate_ttl(ms) when is_integer(ms) and ms >= 1 and ms <= @max_ttl_ms, do: {:ok, ms}
  defp validate_ttl(_other), do: :error

  defp validate_optional_ask(nil), do: {:ok, nil}

  defp validate_optional_ask(request) do
    case Ask.check_request(request) do
      :ok -> {:ok, request}
      _error -> :error
    end
  end

  defp valid_metadata?(%{} = map) do
    case Message.encoded_size(map) do
      {:ok, bytes} when bytes <= @max_metadata_bytes -> true
      _other -> false
    end
  end

  defp valid_metadata?(_other), do: false

  defp has_control?(bin),
    do: Enum.any?(:binary.bin_to_list(bin), &(&1 < 0x20 or &1 == 0x7F))
end
