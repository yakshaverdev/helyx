defmodule Helyx.Session.Server.Executions do
  @moduledoc false
  # Per-turn durable execution ID state (strictly bounded, zero heuristics):
  # - `approvals`: open approval executions keyed by sha256(call_id), reused across
  #   repeated approvals for the same call and consumed by its corresponding joined MCP call.
  # - `active`: currently running tool executions keyed by sha256(call_id).
  # - `unmapped`: FIFO queues of outstanding unmapped ("x:...") execution IDs per
  #   sha256(call_id), capped at `@max_unmapped` total per turn.
  # - `claimed`: reserved `{message_id, position}` slots so duplicate provider call_ids
  #   in one assistant message never share a position.
  # - `bindings`: bound `{message_id, position} => execution_id` from `bind_assistant/2`.
  # - `unjoined_call_ids`: open harness MCP call_ids marked by the provider until joined;
  #   if never joined before close/abort, Core records slot-scoped `:unjoined` markers.

  alias Helyx.Message
  alias Helyx.Session.{Id, Transcript, Turn}
  alias Helyx.Session.Server.{Records, State}

  @max_unmapped 256

  defstruct approvals: %{},
            active: %{},
            unmapped: %{},
            unmapped_count: 0,
            claimed: MapSet.new(),
            bindings: %{},
            unjoined_call_ids: MapSet.new(),
            joined_call_ids: MapSet.new()

  @type execution :: %{
          required(:execution_id) => String.t(),
          required(:message_id) => String.t() | nil,
          required(:position) => non_neg_integer() | nil,
          required(:persist?) => boolean(),
          required(:unmapped?) => boolean(),
          optional(:origin_call_id) => String.t() | nil
        }

  @type t :: %__MODULE__{
          approvals: %{binary() => execution()},
          active: %{binary() => execution()},
          unmapped: %{binary() => :queue.queue(String.t())},
          unmapped_count: non_neg_integer(),
          claimed: MapSet.t({String.t(), non_neg_integer()}),
          bindings: %{{String.t(), non_neg_integer()} => String.t()},
          unjoined_call_ids: MapSet.t(binary()),
          joined_call_ids: MapSet.t(binary())
        }

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Marks an open harness MCP `call_id` as potentially unjoined until a joined `/mcp` request arrives."
  @spec mark_mcp_call_open(State.t(), String.t()) :: State.t()
  def mark_mcp_call_open(
        %State{
          phase: %{turn: %Turn{id: turn_id, executions: %__MODULE__{} = execs} = turn}
        } = state,
        call_id
      )
      when is_binary(call_id) do
    k = key(call_id)

    cond do
      MapSet.member?(execs.joined_call_ids, k) or is_map_key(execs.unmapped, k) ->
        state

      not Transcript.open_call?(state.transcript, turn.partial, call_id) ->
        state

      true ->
        state =
          put_execs(state, %{execs | unjoined_call_ids: MapSet.put(execs.unjoined_call_ids, k)})

        persist_open_unjoined_if_persisted(state, turn_id, call_id)
    end
  end

  def mark_mcp_call_open(state, _call_id), do: state

  defp persist_open_unjoined_if_persisted(state, turn_id, call_id) do
    case Transcript.resolve_call(state.transcript, nil, nil, call_id, MapSet.new()) do
      {:persisted, _exec_id, msg_id, place} ->
        persist_unjoined_slot(state, turn_id, call_id, msg_id, place)

      _other ->
        state
    end
  end

  @doc """
  Resolves and claims an execution identity for a tool request (optionally joined via
  `origin_call_id` or marked `:unjoined`). Returns `{:ok, execution, state}` or
  `{:error, :too_many_unmapped}`.
  """
  @spec resolve_for_tool_request(State.t(), Message.ToolCall.t(), String.t() | :unjoined | nil) ::
          {:ok, execution(), State.t()} | {:error, :too_many_unmapped}
  def resolve_for_tool_request(state, call, origin_call_id \\ nil)

  def resolve_for_tool_request(
        %State{phase: %{turn: %Turn{executions: %__MODULE__{} = execs}}} = state,
        %Message.ToolCall{id: call_id},
        :unjoined
      ) do
    exec = ephemeral_unmapped_exec()
    active = Map.put(execs.active, key(call_id), exec)
    {:ok, exec, put_execs(state, %{execs | active: active})}
  end

  def resolve_for_tool_request(
        %State{phase: %{turn: %Turn{executions: %__MODULE__{} = execs} = turn}} = state,
        %Message.ToolCall{id: call_id},
        origin_call_id
      ) do
    lookup_id = origin_call_id || call_id
    call_key = key(call_id)
    lookup_key = key(lookup_id)

    was_unjoined? =
      is_binary(origin_call_id) and MapSet.member?(execs.unjoined_call_ids, lookup_key)

    execs = note_origin_joined(execs, origin_call_id, lookup_key)

    case origin_call_id && Map.pop(execs.approvals, lookup_key) do
      {existing, approvals} when is_map(existing) ->
        reused =
          existing
          |> Map.put(:origin_call_id, origin_call_id)
          |> mark_joined(was_unjoined?)

        execs =
          %{execs | approvals: approvals, active: Map.put(execs.active, call_key, reused)}
          |> put_slot_binding(reused)

        {:ok, reused, put_execs(state, execs)}

      _other ->
        with {:ok, execution, execs} <-
               resolve_slot(state, turn, execs, lookup_id, origin_call_id) do
          execution = mark_joined(execution, was_unjoined?)
          active = Map.put(execs.active, call_key, execution)
          {:ok, execution, put_execs(state, %{execs | active: active})}
        end
    end
  end

  def resolve_for_tool_request(state, _call, origin_call_id) do
    origin = if is_binary(origin_call_id), do: origin_call_id
    {:ok, %{ephemeral_unmapped_exec() | origin_call_id: origin}, state}
  end

  @doc "Reuses an existing approval execution for `call`, or claims a new one."
  @spec claim_for_approval(State.t(), Message.ToolCall.t()) ::
          {:ok, execution(), State.t()} | {:error, :too_many_unmapped}
  def claim_for_approval(
        %State{phase: %{turn: %Turn{executions: %__MODULE__{} = execs} = turn}} = state,
        %Message.ToolCall{id: call_id}
      ) do
    k = key(call_id)

    case Map.fetch(execs.approvals, k) do
      {:ok, existing} ->
        {:ok, existing, state}

      :error ->
        with {:ok, exec, execs} <- resolve_slot(state, turn, execs, call_id, nil) do
          approvals = Map.put(execs.approvals, k, exec)
          {:ok, exec, put_execs(state, %{execs | approvals: approvals})}
        end
    end
  end

  def claim_for_approval(state, call), do: resolve_for_tool_request(state, call, nil)

  @doc "Returns the active claimed execution for `call`, or claims one if absent."
  @spec fetch_active(State.t(), Message.ToolCall.t()) ::
          {:ok, execution(), State.t()} | {:error, :too_many_unmapped}
  def fetch_active(
        %State{phase: %{turn: %Turn{executions: %__MODULE__{active: active}}}} = state,
        %Message.ToolCall{id: call_id} = call
      ) do
    case Map.fetch(active, key(call_id)) do
      {:ok, exec} -> {:ok, exec, state}
      :error -> resolve_for_tool_request(state, call, nil)
    end
  end

  def fetch_active(state, call), do: resolve_for_tool_request(state, call, nil)

  @doc "Returns `{execution_id, echo_call_id}` for an active tool call."
  @spec active_info(State.t(), String.t()) :: {String.t() | nil, String.t()}
  def active_info(
        %State{phase: %{turn: %Turn{executions: %__MODULE__{active: active}}}},
        call_id
      ) do
    case Map.fetch(active, key(call_id)) do
      {:ok, %{execution_id: exec_id} = exec} ->
        {exec_id, Map.get(exec, :origin_call_id) || call_id}

      :error ->
        {nil, call_id}
    end
  end

  def active_info(_state, call_id), do: {nil, call_id}

  @doc "Marks an active or approval execution as persisted so repeated approvals or joined calls skip duplicate writes."
  @spec mark_persisted(State.t(), String.t(), String.t() | nil) :: State.t()
  def mark_persisted(state, call_id, origin_call_id \\ nil)

  def mark_persisted(
        %State{phase: %{turn: %Turn{executions: %__MODULE__{} = execs}}} = state,
        call_id,
        origin_call_id
      ) do
    k = key(call_id)
    ok = origin_call_id && key(origin_call_id)

    active =
      execs.active
      |> mark_entry_persisted(k)
      |> then(&if(ok, do: mark_entry_persisted(&1, ok), else: &1))

    approvals =
      execs.approvals
      |> mark_entry_persisted(k)
      |> then(&if(ok, do: mark_entry_persisted(&1, ok), else: &1))

    put_execs(state, %{execs | active: active, approvals: approvals})
  end

  def mark_persisted(state, _call_id, _origin_call_id), do: state

  @doc "Marks a Helyx-executed call completed and persists completion status for unmapped calls."
  @spec complete(State.t(), String.t(), term()) :: State.t()
  def complete(
        %State{phase: %{turn: %Turn{id: turn_id, executions: %__MODULE__{} = execs}}} = state,
        call_id,
        result
      ) do
    k = key(call_id)
    {exec, active} = Map.pop(execs.active, k)
    state = put_execs(state, %{execs | active: active})

    case exec do
      %{unmapped?: true, execution_id: exec_id} ->
        echo_id = Map.get(exec, :origin_call_id) || call_id

        Records.tool_execution(state, %{
          "type" => "tool_execution",
          "execution_id" => exec_id,
          "turn_id" => turn_id,
          "call_id" => echo_id,
          "tool" => "",
          "status" => result_status(result)
        })

      _other ->
        state
    end
  end

  def complete(state, _call_id, _result), do: state

  @doc """
  Binds outstanding unmapped executions matching ToolCalls in `assistant` BEFORE
  `assistant` is persisted, reserving `{msg_id, place}` in `claimed` and writing
  `"tool_execution"` binding entries so resume and fork keep original `"x:..."` IDs.
  """
  @spec bind_assistant(State.t(), Message.t()) :: State.t()
  def bind_assistant(
        %State{phase: %{turn: %Turn{id: turn_id, executions: %__MODULE__{}}}} = state,
        %Message{role: :assistant, id: msg_id, content: content}
      )
      when is_binary(msg_id) do
    calls = Enum.with_index(for %Message.ToolCall{} = c <- content, do: c)
    Enum.reduce(calls, state, &bind_assistant_call(&1, &2, turn_id, msg_id))
  end

  def bind_assistant(state, _assistant), do: state

  defp bind_assistant_call({call, place}, acc, turn_id, msg_id) do
    execs = acc.phase.turn.executions

    cond do
      MapSet.member?(execs.claimed, {msg_id, place}) and
          MapSet.member?(execs.unjoined_call_ids, key(call.id)) ->
        persist_unjoined_slot(acc, turn_id, call.id, msg_id, place)

      MapSet.member?(execs.claimed, {msg_id, place}) ->
        acc

      true ->
        bind_unclaimed_assistant_call(call, place, acc, turn_id, msg_id)
    end
  end

  defp bind_unclaimed_assistant_call(call, place, acc, turn_id, msg_id) do
    case pop_unmapped(acc, call.id) do
      {nil, acc} ->
        if MapSet.member?(acc.phase.turn.executions.unjoined_call_ids, key(call.id)),
          do: persist_unjoined_slot(acc, turn_id, call.id, msg_id, place),
          else: acc

      {exec_id, acc} ->
        acc =
          Records.tool_execution(acc, %{
            "type" => "tool_execution",
            "execution_id" => exec_id,
            "turn_id" => turn_id,
            "call_id" => call.id,
            "tool" => call.name,
            "message_id" => msg_id,
            "position" => place,
            "status" => "bound"
          })

        execs = acc.phase.turn.executions

        put_execs(acc, %{
          execs
          | bindings: Map.put(execs.bindings, {msg_id, place}, exec_id),
            claimed: MapSet.put(execs.claimed, {msg_id, place})
        })
    end
  end

  @doc """
  Validates an incoming provider `tool_result` against explicit `execution_id`
  correlation (or `:unjoined` / open unjoined MCP call) and returns
  `{:ok, execution_id, updated_state}` or `:reject`.
  """
  @spec accept_result(
          State.t(),
          String.t(),
          String.t() | :unjoined | nil,
          String.t() | nil,
          non_neg_integer()
        ) :: {:ok, String.t() | nil, State.t()} | :reject
  def accept_result(
        %State{phase: %{turn: %Turn{id: turn_id, executions: %__MODULE__{}}}} = state,
        call_id,
        explicit_exec_id,
        msg_id,
        place
      ) do
    k = key(call_id)

    unjoined? =
      explicit_exec_id == :unjoined or
        (is_nil(explicit_exec_id) and
           MapSet.member?(state.phase.turn.executions.unjoined_call_ids, k))

    if unjoined? do
      state = persist_unjoined_slot(state, turn_id, call_id, msg_id, place)
      execs = clear_slot(state.phase.turn.executions, k, msg_id, place)
      {:ok, nil, put_execs(state, execs)}
    else
      accept_bound_result(state, k, call_id, explicit_exec_id, msg_id, place)
    end
  end

  def accept_result(state, _call_id, :unjoined, _msg_id, _place), do: {:ok, nil, state}

  def accept_result(state, _call_id, explicit_exec_id, msg_id, place) do
    exec_id = if is_binary(msg_id), do: Transcript.execution_id(msg_id, place)

    if is_binary(explicit_exec_id) and explicit_exec_id != exec_id,
      do: :reject,
      else: {:ok, exec_id, state}
  end

  @doc "Resolves and clears the execution ID for an aborted open call."
  @spec consume_abort(State.t(), String.t(), String.t() | nil, non_neg_integer()) ::
          {String.t() | nil, State.t()}
  def consume_abort(
        %State{phase: %{turn: %Turn{id: turn_id, executions: %__MODULE__{}}}} = state,
        call_id,
        msg_id,
        place
      ) do
    k = key(call_id)

    if MapSet.member?(state.phase.turn.executions.unjoined_call_ids, k) do
      state = persist_unjoined_slot(state, turn_id, call_id, msg_id, place)
      execs = clear_slot(state.phase.turn.executions, k, msg_id, place)
      {nil, put_execs(state, execs)}
    else
      {exec_id, state} = resolve_for_result(state, call_id, msg_id, place)
      execs = clear_slot(state.phase.turn.executions, k, msg_id, place)
      {exec_id, put_execs(state, execs)}
    end
  end

  def consume_abort(state, _call_id, msg_id, place) do
    exec_id = if is_binary(msg_id), do: Transcript.execution_id(msg_id, place)
    {exec_id, state}
  end

  @doc "Maps a tool result tuple to a durable `tool_execution` completion status string."
  @spec result_status(term()) :: String.t()
  def result_status({:ok, _}), do: "completed"
  def result_status({:ok, _, _}), do: "completed"
  def result_status({:error, "aborted"}), do: "aborted"
  def result_status({:error, "aborted", _}), do: "aborted"
  def result_status(_other), do: "error"

  defp accept_bound_result(state, k, call_id, explicit_exec_id, msg_id, place) do
    expected = peek_for_result(state, call_id, msg_id, place)

    if is_binary(explicit_exec_id) and explicit_exec_id != expected do
      :reject
    else
      {exec_id, state} = resolve_for_result(state, call_id, msg_id, place)
      execs = clear_slot(state.phase.turn.executions, k, msg_id, place)
      {:ok, exec_id, put_execs(state, execs)}
    end
  end

  defp resolve_slot(state, turn, execs, lookup_id, origin_call_id) do
    effective_claimed =
      reserve_partial_unmapped(
        turn.partial,
        turn.message_id,
        lookup_id,
        execs.unmapped,
        execs.claimed
      )

    case Transcript.resolve_call(
           state.transcript,
           turn.partial,
           turn.message_id,
           lookup_id,
           effective_claimed
         ) do
      {:persisted, exec_id, msg_id, place} ->
        claim_resolved_slot(execs, exec_id, msg_id, place, false, origin_call_id)

      {:partial, exec_id, msg_id, place} ->
        claim_resolved_slot(execs, exec_id, msg_id, place, true, origin_call_id)

      :unmapped ->
        if is_binary(origin_call_id) and
             Transcript.open_call?(state.transcript, turn.partial, lookup_id) do
          {:ok, ephemeral_unmapped_exec(), execs}
        else
          allocate_unmapped(execs, lookup_id, origin_call_id)
        end
    end
  end

  defp claim_resolved_slot(execs, exec_id, msg_id, place, persist?, origin_call_id) do
    exec = %{
      execution_id: exec_id,
      message_id: msg_id,
      position: place,
      persist?: persist?,
      unmapped?: false,
      origin_call_id: origin_call_id
    }

    execs = %{
      execs
      | claimed: MapSet.put(execs.claimed, {msg_id, place}),
        bindings: Map.put(execs.bindings, {msg_id, place}, exec_id)
    }

    {:ok, exec, execs}
  end

  defp reserve_partial_unmapped(partial, msg_id, call_id, unmapped, claimed)
       when is_list(partial) and is_binary(msg_id) do
    case Map.fetch(unmapped, key(call_id)) do
      {:ok, q} ->
        reserve_n_partial_slots(partial, msg_id, call_id, :queue.len(q), claimed)

      :error ->
        claimed
    end
  end

  defp reserve_partial_unmapped(_partial, _msg_id, _call_id, _unmapped, claimed), do: claimed

  defp reserve_n_partial_slots(partial, msg_id, call_id, count, claimed) when count > 0 do
    partial
    |> Enum.reverse()
    |> Enum.filter(&match?(%Message.ToolCall{}, &1))
    |> Enum.with_index()
    |> Enum.reduce_while({count, claimed}, fn
      {%Message.ToolCall{id: ^call_id}, place}, {left, acc} ->
        reserve_one_slot(msg_id, place, left, acc)

      _other, acc ->
        {:cont, acc}
    end)
    |> elem(1)
  end

  defp reserve_n_partial_slots(_partial, _msg_id, _call_id, _count, claimed), do: claimed

  defp reserve_one_slot(msg_id, place, left, acc) do
    if MapSet.member?(acc, {msg_id, place}) do
      {:cont, {left, acc}}
    else
      next = MapSet.put(acc, {msg_id, place})
      if left == 1, do: {:halt, {0, next}}, else: {:cont, {left - 1, next}}
    end
  end

  defp ephemeral_unmapped_exec do
    %{
      execution_id: "x:" <> Id.new(),
      message_id: nil,
      position: nil,
      persist?: true,
      unmapped?: true,
      origin_call_id: nil
    }
  end

  defp note_origin_joined(execs, origin_call_id, lookup_key) when is_binary(origin_call_id) do
    %{
      execs
      | unjoined_call_ids: MapSet.delete(execs.unjoined_call_ids, lookup_key),
        joined_call_ids: MapSet.put(execs.joined_call_ids, lookup_key)
    }
  end

  defp note_origin_joined(execs, _origin_call_id, _lookup_key), do: execs

  defp put_slot_binding(execs, %{execution_id: exec_id, message_id: msg_id, position: place})
       when is_binary(exec_id) and is_binary(msg_id) and is_integer(place),
       do: %{execs | bindings: Map.put(execs.bindings, {msg_id, place}, exec_id)}

  defp put_slot_binding(execs, _exec), do: execs

  defp allocate_unmapped(%__MODULE__{unmapped_count: count}, _lookup_id, _origin_call_id)
       when count >= @max_unmapped,
       do: {:error, :too_many_unmapped}

  defp allocate_unmapped(%__MODULE__{} = execs, lookup_id, origin_call_id) do
    exec_id = "x:" <> Id.new()
    k = key(lookup_id)
    q = Map.get(execs.unmapped, k, :queue.new())

    exec = %{
      execution_id: exec_id,
      message_id: nil,
      position: nil,
      persist?: true,
      unmapped?: true,
      origin_call_id: origin_call_id
    }

    execs = %{
      execs
      | unmapped: Map.put(execs.unmapped, k, :queue.in(exec_id, q)),
        unmapped_count: execs.unmapped_count + 1
    }

    {:ok, exec, execs}
  end

  defp peek_for_result(state, call_id, msg_id, place) do
    execs = state.phase.turn.executions

    Map.get(execs.bindings, {msg_id, place}) ||
      peek_unmapped(execs, key(call_id)) ||
      if(is_binary(msg_id), do: Transcript.execution_id(msg_id, place))
  end

  defp peek_unmapped(%__MODULE__{unmapped: unmapped}, k) do
    with {:ok, q} <- Map.fetch(unmapped, k),
         {:value, id} <- :queue.peek(q) do
      id
    else
      _other -> nil
    end
  end

  defp resolve_for_result(state, call_id, msg_id, place) do
    execs = state.phase.turn.executions

    case Map.fetch(execs.bindings, {msg_id, place}) do
      {:ok, id} ->
        {id, state}

      :error ->
        case pop_unmapped(state, call_id) do
          {id, state} when is_binary(id) ->
            {id, state}

          {nil, state} ->
            {if(is_binary(msg_id), do: Transcript.execution_id(msg_id, place)), state}
        end
    end
  end

  defp pop_unmapped(
         %State{phase: %{turn: %Turn{executions: %__MODULE__{unmapped: unmapped} = execs}}} =
           state,
         call_id
       ) do
    k = key(call_id)

    with {:ok, q} <- Map.fetch(unmapped, k),
         {{:value, exec_id}, rest} <- :queue.out(q) do
      unmapped =
        if :queue.is_empty(rest), do: Map.delete(unmapped, k), else: Map.put(unmapped, k, rest)

      execs = %{execs | unmapped: unmapped, unmapped_count: max(execs.unmapped_count - 1, 0)}
      {exec_id, put_execs(state, execs)}
    else
      _other -> {nil, state}
    end
  end

  defp persist_unjoined_slot(state, turn_id, call_id, msg_id, place)
       when is_binary(msg_id) and is_integer(place) and place >= 0 do
    Records.tool_execution(state, %{
      "type" => "tool_execution",
      "execution_id" => nil,
      "turn_id" => turn_id,
      "call_id" => call_id,
      "tool" => "",
      "message_id" => msg_id,
      "position" => place,
      "status" => "unjoined"
    })
  end

  defp persist_unjoined_slot(state, _turn_id, _call_id, _msg_id, _place), do: state

  defp clear_slot(%__MODULE__{} = execs, k, msg_id, place) do
    slot = {msg_id, place}

    %{
      execs
      | approvals: Map.delete(execs.approvals, k),
        active: Map.delete(execs.active, k),
        claimed: MapSet.delete(execs.claimed, slot),
        bindings: Map.delete(execs.bindings, slot),
        unjoined_call_ids: MapSet.delete(execs.unjoined_call_ids, k),
        joined_call_ids: MapSet.delete(execs.joined_call_ids, k)
    }
  end

  defp mark_joined(execution, true), do: Map.merge(execution, %{joined?: true, persist?: true})
  defp mark_joined(execution, false), do: execution

  defp mark_entry_persisted(map, k) do
    case Map.fetch(map, k) do
      {:ok, exec} -> Map.put(map, k, %{exec | persist?: false})
      :error -> map
    end
  end

  defp key(call_id) when is_binary(call_id), do: :crypto.hash(:sha256, call_id)

  defp put_execs(%State{phase: %{turn: %Turn{} = turn} = phase} = state, execs),
    do: %{state | phase: %{phase | turn: %{turn | executions: execs}}}
end
