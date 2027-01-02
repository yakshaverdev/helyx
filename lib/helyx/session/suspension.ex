defmodule Helyx.Session.Suspension do
  @moduledoc false
  # Durable mid-turn suspension data model backed by SQLite (`Helyx.Store.Suspension`).
  # Keeps parked tool calls (awaiting `Session.deliver_result/3` or `Session.answer/3`)
  # and durable `before_tool` approval asks across `IdleStop` unloads and restarts.

  alias Helyx.{Message, ModelRef, UIBlock}
  alias Helyx.Message.{Content, ToolCall}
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
      :accepted,
      stage: :waiting,
      hook_answers: %{},
      source_timed_out?: false,
      arguments: %{},
      metadata: %{}
    ]

    @type kind :: :tool | :approval_ask
    @type stage :: :waiting | :accepted | :executing
    @type delivery ::
            {:result,
             {:ok | :error, String.t() | [Message.content_block()]}
             | {:ok | :error, String.t() | [Message.content_block()], [UIBlock.t()]}}
            | {:answer, map()}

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
            hook_answers: %{String.t() => map()},
            expires_at: integer() | nil,
            stage: stage(),
            source_timed_out?: boolean(),
            accepted: delivery() | nil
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
    :sources_timer,
    items: [],
    any_delivered: false
  ]

  @type t :: %__MODULE__{
          turn_id: String.t(),
          message_id: String.t(),
          model: ModelRef.t(),
          modes: map(),
          start: non_neg_integer(),
          items: [Item.t()],
          any_delivered: boolean(),
          timer: reference() | nil,
          sources_timer: reference() | nil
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
           | {:ok | :error, String.t() | [Message.content_block()], [UIBlock.t()]}}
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
         {:ok, checked_blocks} <- UIBlock.check_list(ui_blocks) do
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

  @spec token_hash(String.t()) :: binary()
  def token_hash(token) when is_binary(token), do: :crypto.hash(:sha256, token)

  @spec expires_at(pos_integer() | nil, integer()) :: integer() | nil
  def expires_at(nil, _now_ms), do: nil
  def expires_at(ttl_ms, now_ms) when is_integer(ttl_ms) and ttl_ms > 0, do: now_ms + ttl_ms

  @spec asks(t() | nil) :: [Helyx.Session.Snapshot.ask()]
  def asks(nil), do: []
  def asks(%__MODULE__{items: items}), do: waiting_asks(items)

  @spec waiting_asks([Item.t()]) :: [Helyx.Session.Snapshot.ask()]
  def waiting_asks(items) when is_list(items) do
    for %Item{ask_id: ask_id, stage: :waiting} = item <- items,
        is_binary(ask_id),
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
  def next_expiry_ms(%__MODULE__{items: items}, now_ms) do
    expiries =
      for %Item{stage: :waiting, expires_at: exp} <- items,
          is_integer(exp),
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
  def partition_expired(%__MODULE__{items: items}, now_ms) do
    Enum.split_with(items, fn %Item{stage: stage, expires_at: exp} ->
      stage == :waiting and is_integer(exp) and exp <= now_ms
    end)
  end

  @doc "Drops any parked items whose tool call already has a persisted `:tool_result`."
  @spec drop_answered(t(), [Message.t()]) :: t()
  def drop_answered(%__MODULE__{items: items} = susp, messages) do
    answered_ids = answered_call_ids_after(messages, susp.message_id)
    remaining = Enum.reject(items, &MapSet.member?(answered_ids, &1.call_id))
    any_delivered = susp.any_delivered or length(remaining) < length(items)
    %{susp | items: remaining, any_delivered: any_delivered}
  end

  @doc "Hydrates `item.arguments` from the already-persisted assistant message in `messages`."
  @spec hydrate_arguments(t(), [Message.t()]) :: {:ok, t()} | {:error, term()}
  def hydrate_arguments(%__MODULE__{items: []} = susp, _messages), do: {:ok, susp}

  def hydrate_arguments(%__MODULE__{items: items} = susp, messages) do
    msg_index =
      for %Message{role: :assistant, id: id} = msg <- messages, is_binary(id), into: %{} do
        calls =
          msg.content
          |> Enum.filter(&match?(%ToolCall{}, &1))
          |> Enum.with_index()
          |> Map.new(fn {call, idx} -> {idx, call} end)

        {id, calls}
      end

    Enum.reduce_while(items, {:ok, []}, fn %Item{} = item, {:ok, acc} ->
      case get_in(msg_index, [item.message_id, item.position]) do
        %ToolCall{id: call_id, arguments: args} when call_id == item.call_id ->
          {:cont, {:ok, [%{item | arguments: args} | acc]}}

        _missing ->
          {:halt, {:error, {:invalid_entry, "a suspension item references a missing tool call"}}}
      end
    end)
    |> case do
      {:ok, hydrated} -> {:ok, %{susp | items: Enum.reverse(hydrated)}}
      {:error, _} = error -> error
    end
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

  @doc false
  @spec encode_modes(map()) :: map()
  def encode_modes(modes) do
    %{
      "permission_mode" => Atom.to_string(modes.permission_mode),
      "interaction_mode" => Atom.to_string(modes.interaction_mode),
      "effort" => modes[:effort]
    }
  end

  @doc false
  @spec decode_modes(term()) :: {:ok, map()} | :error
  def decode_modes(%{"permission_mode" => pm, "interaction_mode" => im} = map) do
    with {:ok, perm} <- decode_permission_mode(pm),
         {:ok, inter} <- decode_interaction_mode(im),
         {:ok, effort} <- decode_optional_string(map["effort"]) do
      {:ok, %{permission_mode: perm, interaction_mode: inter, effort: effort}}
    end
  end

  def decode_modes(_other), do: :error

  @doc false
  @spec encode_delivery(Item.delivery()) :: map()
  def encode_delivery({:answer, answer}), do: %{"kind" => "answer", "answer" => answer}

  def encode_delivery({:result, {status, content}}) do
    Map.merge(%{"kind" => "result", "status" => Atom.to_string(status)}, encode_content(content))
  end

  def encode_delivery({:result, {status, content, ui_blocks}}) do
    encode_delivery({:result, {status, content}})
    |> Map.put("ui_blocks", ui_blocks)
  end

  @doc false
  @spec decode_delivery(term()) :: {:ok, Item.delivery()} | :error
  def decode_delivery(%{"kind" => "answer", "answer" => answer}) when is_map(answer) do
    case Helyx.Session.check_answer(answer) do
      :ok -> {:ok, {:answer, answer}}
      _error -> :error
    end
  end

  def decode_delivery(%{"kind" => "result", "status" => status_str} = map)
      when status_str in ["ok", "error"] do
    status = if status_str == "ok", do: :ok, else: :error

    with {:ok, content} <- decode_delivery_content(map),
         {:ok, result} <- build_decoded_result(status, content, map["ui_blocks"]) do
      {:ok, {:result, result}}
    end
  end

  def decode_delivery(_other), do: :error

  @doc false
  @spec decode_hook_answers(term()) :: {:ok, %{String.t() => map()}} | :error
  def decode_hook_answers(nil), do: {:ok, %{}}

  def decode_hook_answers(%{} = map) when map_size(map) <= 64 do
    valid? =
      Enum.all?(map, fn {k, v} ->
        is_binary(k) and k != "" and Helyx.Session.check_answer(v) == :ok
      end)

    if valid?, do: {:ok, map}, else: :error
  end

  def decode_hook_answers(_other), do: :error

  @doc false
  @spec decode_row(list(), [list()]) :: {:ok, t()} | {:error, term()}
  def decode_row(
        [turn_id, msg_id, model_str, modes_json, start, any_delivered],
        call_rows
      )
      when is_binary(turn_id) and turn_id != "" and is_binary(msg_id) and
             is_binary(model_str) and is_binary(modes_json) and
             is_integer(start) and start >= 0 and any_delivered in [0, 1] and
             length(call_rows) <= @max_items do
    with true <- Id.valid?(msg_id),
         {:ok, model} <- ModelRef.parse(model_str),
         {:ok, modes_map} <- Helyx.JSON.decode(modes_json),
         {:ok, modes} <- decode_modes(modes_map),
         {:ok, items} <- decode_call_rows(call_rows) do
      {:ok,
       %__MODULE__{
         turn_id: turn_id,
         message_id: msg_id,
         model: model,
         modes: modes,
         start: start,
         any_delivered: any_delivered == 1,
         items: items
       }}
    else
      _other -> {:error, {:invalid_entry, "a suspension row is not valid"}}
    end
  end

  def decode_row(_row, _calls), do: {:error, {:invalid_entry, "a suspension row is not valid"}}

  defp decode_call_rows(rows) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
      case decode_call_row(row) do
        {:ok, item} -> {:cont, {:ok, [item | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      :error -> :error
    end
  end

  defp decode_call_row([
         call_id,
         kind_str,
         tool,
         exec_id,
         msg_id,
         pos,
         token,
         meta_json,
         ask_id,
         req_json,
         hook,
         answers_json,
         stage_str,
         accepted_json,
         expires_at
       ])
       when is_binary(call_id) and call_id != "" and is_binary(tool) and tool != "" and
              is_binary(msg_id) and is_integer(pos) and pos >= 0 and is_binary(meta_json) and
              is_binary(answers_json) do
    with {:ok, kind} <- decode_kind(kind_str),
         true <- Message.execution_id?(exec_id),
         true <- Id.valid?(msg_id),
         {:ok, token} <- decode_item_token(kind, token),
         {:ok, metadata} <- decode_metadata_json(meta_json),
         {:ok, ask_id, request} <- decode_item_ask_json(kind, ask_id, req_json),
         {:ok, hook} <- decode_item_hook(kind, hook),
         {:ok, hook_answers} <- decode_answers_json(answers_json),
         {:ok, expires_at} <- decode_optional_int(expires_at),
         {:ok, stage, accepted} <- decode_stage_json(stage_str, accepted_json) do
      {:ok,
       %Item{
         kind: kind,
         call_id: call_id,
         tool: tool,
         execution_id: exec_id,
         message_id: msg_id,
         position: pos,
         token: token,
         metadata: metadata,
         ask_id: ask_id,
         request: request,
         hook: hook,
         hook_answers: hook_answers,
         expires_at: expires_at,
         stage: stage,
         accepted: accepted
       }}
    else
      _other -> :error
    end
  end

  defp decode_call_row(_other), do: :error

  defp decode_metadata_json(json) do
    with {:ok, %{} = map} <- Helyx.JSON.decode(json),
         true <- valid_metadata?(map),
         do: {:ok, map},
         else: (_ -> :error)
  end

  defp decode_item_ask_json(:tool, nil, nil), do: {:ok, nil, nil}

  defp decode_item_ask_json(kind, ask_id, req_json)
       when kind in [:tool, :approval_ask] and is_binary(ask_id) and ask_id != "" and
              is_binary(req_json) do
    with {:ok, %{} = req} <- Helyx.JSON.decode(req_json),
         :ok <- Ask.check_request(req),
         do: {:ok, ask_id, req},
         else: (_ -> :error)
  end

  defp decode_item_ask_json(_kind, _ask_id, _req_json), do: :error

  defp decode_answers_json(json) do
    with {:ok, map} <- Helyx.JSON.decode(json),
         {:ok, checked} <- decode_hook_answers(map),
         do: {:ok, checked},
         else: (_ -> :error)
  end

  defp decode_stage_json("waiting", nil), do: {:ok, :waiting, nil}
  defp decode_stage_json("executing", nil), do: {:ok, :executing, nil}

  defp decode_stage_json("accepted", json) when is_binary(json) do
    with {:ok, raw} <- Helyx.JSON.decode(json),
         {:ok, delivery} <- decode_delivery(raw),
         do: {:ok, :accepted, delivery},
         else: (_ -> :error)
  end

  defp decode_stage_json(_stage, _accepted), do: :error

  defp answered_call_ids_after(messages, message_id) do
    messages
    |> Enum.drop_while(&(&1.id != message_id))
    |> case do
      [_assistant | tail] ->
        tail
        |> Enum.take_while(&match?(%Message{role: :tool_result}, &1))
        |> MapSet.new(& &1.tool_call_id)

      [] ->
        MapSet.new()
    end
  end

  defp decode_permission_mode("supervised"), do: {:ok, :supervised}
  defp decode_permission_mode("auto_accept_edits"), do: {:ok, :auto_accept_edits}
  defp decode_permission_mode("auto"), do: {:ok, :auto}
  defp decode_permission_mode("full_access"), do: {:ok, :full_access}
  defp decode_permission_mode(_other), do: :error

  defp decode_interaction_mode("default"), do: {:ok, :default}
  defp decode_interaction_mode("plan"), do: {:ok, :plan}
  defp decode_interaction_mode(_other), do: :error

  defp encode_content(text) when is_binary(text), do: %{"text" => text}

  defp encode_content(blocks) when is_list(blocks),
    do: %{"blocks" => Enum.map(blocks, &Message.JSON.block_to_map/1)}

  defp decode_delivery_content(%{"text" => text}) when is_binary(text), do: {:ok, text}

  defp decode_delivery_content(%{"blocks" => raw_blocks}) when is_list(raw_blocks) do
    Enum.reduce_while(raw_blocks, {:ok, []}, fn raw, {:ok, acc} ->
      case decode_content_block(raw) do
        {:ok, block} -> {:cont, {:ok, [block | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, blocks} -> {:ok, Enum.reverse(blocks)}
      :error -> :error
    end
  end

  defp decode_delivery_content(_other), do: :error

  defp decode_content_block(%{"type" => "text", "text" => text}) when is_binary(text),
    do: {:ok, %Message.Text{text: text}}

  defp decode_content_block(%{"type" => type} = raw) when type in ["data", "image", "file_ref"] do
    case Content.decode_user_block(raw) do
      {:ok, block} -> {:ok, block}
      {:error, _} -> :error
    end
  end

  defp decode_content_block(_other), do: :error

  defp build_decoded_result(status, content, nil) do
    case validate_delivery_result({status, content}) do
      {:ok, normalized} -> {:ok, normalized}
      {:error, _} -> :error
    end
  end

  defp build_decoded_result(status, content, ui_blocks) do
    case validate_delivery_result({status, content, ui_blocks}) do
      {:ok, normalized} -> {:ok, normalized}
      {:error, _} -> :error
    end
  end

  defp decode_kind("tool"), do: {:ok, :tool}
  defp decode_kind("approval_ask"), do: {:ok, :approval_ask}
  defp decode_kind(_other), do: :error

  defp decode_item_token(:tool, token),
    do: if(valid_token?(token), do: {:ok, token}, else: :error)

  defp decode_item_token(:approval_ask, nil), do: {:ok, nil}
  defp decode_item_token(_kind, _other), do: :error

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

  defp valid_metadata?(%{} = map) when not is_struct(map) do
    encoded = JSON.encode!(map)

    byte_size(encoded) <= @max_metadata_bytes and
      match?({:ok, decoded} when is_map(decoded), Helyx.JSON.decode(encoded))
  rescue
    _ -> false
  end

  defp valid_metadata?(_other), do: false

  defp has_control?(bin),
    do: Enum.any?(:binary.bin_to_list(bin), &(&1 < 0x20 or &1 == 0x7F))
end
