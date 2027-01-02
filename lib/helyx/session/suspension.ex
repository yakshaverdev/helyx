defmodule Helyx.Session.Suspension do
  @moduledoc false
  # Durable mid-turn suspension state persisted in `Helyx.Store` as `"suspension"`
  # entries. Keeps parked tool calls (awaiting `Session.deliver_result/3` or
  # `Session.answer/3`) and durable `before_tool` approval asks (awaiting
  # `Session.answer/3`) across `IdleStop` unloads and server restarts without
  # duplicating tool call arguments (hydrated from the persisted assistant message).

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
      approved_hooks: [],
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
            expires_at: integer() | nil,
            stage: stage(),
            approved_hooks: [String.t()],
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
          sources_timer: reference() | :expired | nil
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

  @spec token_hashes(t()) :: [binary()]
  def token_hashes(%__MODULE__{items: items}) do
    for %Item{token: token} <- items, is_binary(token), do: token_hash(token)
  end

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
      "any_delivered" => susp.any_delivered,
      "items" => if(status == :suspended, do: Enum.map(susp.items, &encode_item/1), else: [])
    }
  end

  @spec encode_accepted_entry(String.t(), String.t(), Item.delivery()) :: map()
  def encode_accepted_entry(turn_id, call_id, delivery)
      when is_binary(turn_id) and is_binary(call_id) do
    %{
      "status" => "accepted",
      "turn_id" => turn_id,
      "call_id" => call_id,
      "accepted" => encode_delivery(delivery)
    }
  end

  @spec attach_accepted(t(), %{String.t() => Item.delivery()}) :: {:ok, t()} | {:error, term()}
  def attach_accepted(%__MODULE__{items: items} = susp, deliveries) when is_map(deliveries) do
    Enum.reduce_while(items, {:ok, []}, fn
      %Item{stage: :accepted, call_id: cid, accepted: nil} = item, {:ok, acc} ->
        case Map.fetch(deliveries, cid) do
          {:ok, delivery} ->
            {:cont, {:ok, [%{item | accepted: delivery} | acc]}}

          :error ->
            {:halt, {:error, {:invalid_entry, "an accepted suspension item has no delivery"}}}
        end

      item, {:ok, acc} ->
        {:cont, {:ok, [item | acc]}}
    end)
    |> case do
      {:ok, list} -> {:ok, %{susp | items: Enum.reverse(list)}}
      {:error, _} = error -> error
    end
  end

  @spec apply_accepted(t(), String.t(), Item.delivery()) :: t()
  def apply_accepted(%__MODULE__{items: items} = susp, call_id, delivery) do
    updated =
      Enum.map(items, fn
        %Item{call_id: ^call_id} = item -> %{item | stage: :accepted, accepted: delivery}
        other -> other
      end)

    %{susp | items: updated, any_delivered: true}
  end

  @spec decode_entry(map()) ::
          {:ok,
           {:suspended, t()} | {:accepted, String.t(), String.t(), Item.delivery()} | :cleared}
          | {:error, term()}
  def decode_entry(%{"status" => status, "turn_id" => turn_id})
      when status in ["resumed", "cancelled", "expired"] and is_binary(turn_id) and turn_id != "",
      do: {:ok, :cleared}

  def decode_entry(%{
        "status" => "accepted",
        "turn_id" => turn_id,
        "call_id" => call_id,
        "accepted" => %{} = raw
      })
      when is_binary(turn_id) and turn_id != "" and is_binary(call_id) and call_id != "" do
    case decode_delivery(raw) do
      {:ok, delivery} -> {:ok, {:accepted, turn_id, call_id, delivery}}
      :error -> {:error, {:invalid_entry, "a suspension accepted entry is not valid"}}
    end
  end

  def decode_entry(
        %{
          "status" => "suspended",
          "turn_id" => turn_id,
          "message_id" => msg_id,
          "model" => model_str,
          "modes" => %{} = modes_map,
          "start" => start,
          "items" => items_raw
        } = entry
      )
      when is_binary(turn_id) and turn_id != "" and is_binary(msg_id) and is_binary(model_str) and
             is_integer(start) and start >= 0 and is_list(items_raw) and items_raw != [] and
             length(items_raw) <= @max_items do
    with true <- Id.valid?(msg_id),
         {:ok, model} <- ModelRef.parse(model_str),
         {:ok, modes} <- decode_modes(modes_map),
         {:ok, any_delivered} <- decode_optional_bool(entry["any_delivered"], false),
         {:ok, items} <- decode_items(items_raw) do
      {:ok,
       {:suspended,
        %__MODULE__{
          turn_id: turn_id,
          message_id: msg_id,
          model: model,
          modes: modes,
          start: start,
          any_delivered: any_delivered,
          items: items
        }}}
    else
      _other -> {:error, {:invalid_entry, "a suspension entry is not valid"}}
    end
  end

  def decode_entry(_other), do: {:error, {:invalid_entry, "a suspension entry is not valid"}}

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
      "execution_id" => item.execution_id,
      "message_id" => item.message_id,
      "position" => item.position,
      "token" => item.token,
      "metadata" => item.metadata,
      "ask_id" => item.ask_id,
      "request" => item.request,
      "hook" => item.hook,
      "approved_hooks" => item.approved_hooks,
      "expires_at" => item.expires_at,
      "stage" => Atom.to_string(item.stage)
    }
  end

  defp encode_delivery({:answer, answer}), do: %{"kind" => "answer", "answer" => answer}

  defp encode_delivery({:result, {status, content}}) do
    Map.merge(%{"kind" => "result", "status" => Atom.to_string(status)}, encode_content(content))
  end

  defp encode_delivery({:result, {status, content, ui_blocks}}) do
    encode_delivery({:result, {status, content}})
    |> Map.put("ui_blocks", ui_blocks)
  end

  defp encode_content(text) when is_binary(text), do: %{"text" => text}

  defp encode_content(blocks) when is_list(blocks),
    do: %{"blocks" => Enum.map(blocks, &Message.JSON.block_to_map/1)}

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
         {:ok, approved_hooks} <- decode_approved_hooks(map["approved_hooks"]),
         {:ok, expires_at} <- decode_optional_int(map["expires_at"]),
         {:ok, stage, accepted} <- decode_stage_and_accepted(map["stage"], map["accepted"]) do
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
         approved_hooks: approved_hooks,
         expires_at: expires_at,
         stage: stage,
         accepted: accepted
       }}
    else
      _other -> :error
    end
  end

  defp decode_item(_other), do: :error

  defp decode_stage_and_accepted(nil, nil), do: {:ok, :waiting, nil}
  defp decode_stage_and_accepted("waiting", nil), do: {:ok, :waiting, nil}
  defp decode_stage_and_accepted("executing", nil), do: {:ok, :executing, nil}
  defp decode_stage_and_accepted("accepted", nil), do: {:ok, :accepted, nil}

  defp decode_stage_and_accepted("accepted", %{} = raw) do
    with {:ok, delivery} <- decode_delivery(raw),
         do: {:ok, :accepted, delivery}
  end

  defp decode_stage_and_accepted(_stage, _accepted), do: :error

  defp decode_approved_hooks(nil), do: {:ok, []}

  defp decode_approved_hooks(list) when is_list(list) and length(list) <= 64 do
    if Enum.all?(list, &(is_binary(&1) and &1 != "")),
      do: {:ok, Enum.uniq(list)},
      else: :error
  end

  defp decode_approved_hooks(_other), do: :error

  defp decode_delivery(%{"kind" => "answer", "answer" => answer}) when is_map(answer) do
    case Helyx.Session.check_answer(answer) do
      :ok -> {:ok, {:answer, answer}}
      _error -> :error
    end
  end

  defp decode_delivery(%{"kind" => "result", "status" => status_str} = map)
       when status_str in ["ok", "error"] do
    status = if status_str == "ok", do: :ok, else: :error

    with {:ok, content} <- decode_delivery_content(map),
         {:ok, result} <- build_decoded_result(status, content, map["ui_blocks"]) do
      {:ok, {:result, result}}
    end
  end

  defp decode_delivery(_other), do: :error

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

  defp decode_optional_bool(nil, default), do: {:ok, default}
  defp decode_optional_bool(v, _default) when is_boolean(v), do: {:ok, v}
  defp decode_optional_bool(_other, _default), do: :error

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
