defmodule Helyx.Session.Server.Executions do
  @moduledoc false
  # Per-turn durable execution ID state:
  # - reserves {message_id, position} slots so duplicate provider call_ids get distinct IDs
  # - tracks outstanding unmapped ("x:...") executions in a bounded FIFO per call_id hash
  #   (<= 256 total entries, SQL-filtered Store fallback if overflowed) and binds them to
  #   assistant messages before persistence so resume and fork keep the original ID
  # - rejects stale duplicate replies (both explicit 4-tuple execution_id and 3-tuple digest
  #   matching previously closed executions while a call is running or awaiting a different result)
  # - records slot-scoped :unjoined markers when a provider reports an unjoined harness MCP echo

  alias Helyx.{Message, Store}
  alias Helyx.Session.{Id, Transcript, Turn}
  alias Helyx.Session.Server.{Records, State}

  @max_unmapped 256
  @max_digest_keys 256
  @max_digests_per_key 8

  defstruct active: %{},
            unmapped: %{},
            unmapped_order: :queue.new(),
            unmapped_count: 0,
            unmapped_overflow?: false,
            claimed: MapSet.new(),
            bindings: %{},
            closed_digests: %{},
            closed_order: :queue.new(),
            pending_digests: %{},
            pending_order: :queue.new()

  @type execution :: %{
          required(:execution_id) => String.t(),
          required(:message_id) => String.t() | nil,
          required(:position) => non_neg_integer() | nil,
          required(:persist?) => boolean(),
          required(:unmapped?) => boolean(),
          optional(:origin_call_id) => String.t() | nil
        }

  @type t :: %__MODULE__{
          active: %{binary() => execution()},
          unmapped: %{binary() => :queue.queue(String.t())},
          unmapped_order: :queue.queue({binary(), String.t()}),
          unmapped_count: non_neg_integer(),
          unmapped_overflow?: boolean(),
          claimed: MapSet.t({String.t(), non_neg_integer()}),
          bindings: %{{String.t(), non_neg_integer()} => String.t()},
          closed_digests: %{binary() => MapSet.t(binary())},
          closed_order: :queue.queue(binary()),
          pending_digests: %{binary() => MapSet.t(binary())},
          pending_order: :queue.queue(binary())
        }

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Resolves and claims an execution identity for a tool request (optionally joined via `origin_call_id`)."
  @spec resolve_for_tool_request(State.t(), Message.ToolCall.t(), String.t() | nil) ::
          {execution(), State.t()}
  def resolve_for_tool_request(state, call, origin_call_id \\ nil)

  def resolve_for_tool_request(
        %State{phase: %{turn: %Turn{executions: %__MODULE__{} = execs} = turn}} = state,
        %Message.ToolCall{id: call_id},
        origin_call_id
      ) do
    lookup_id = origin_call_id || call_id
    call_key = key(call_id)
    lookup_key = key(lookup_id)

    case origin_call_id && Map.fetch(execs.active, lookup_key) do
      {:ok, existing} ->
        reused = %{existing | persist?: false, origin_call_id: origin_call_id}
        active = Map.put(execs.active, call_key, reused)
        {reused, put_execs(state, %{execs | active: active})}

      _other ->
        {execution, execs} = resolve_slot(state, turn, execs, lookup_id, origin_call_id)

        active =
          execs.active
          |> Map.put(call_key, execution)
          |> then(&if(origin_call_id, do: Map.put(&1, lookup_key, execution), else: &1))

        {execution, put_execs(state, %{execs | active: active})}
    end
  end

  def resolve_for_tool_request(state, _call, origin_call_id) do
    exec = %{
      execution_id: "x:" <> Id.new(),
      message_id: nil,
      position: nil,
      persist?: true,
      unmapped?: true,
      origin_call_id: origin_call_id
    }

    {exec, state}
  end

  @doc "Returns the active claimed execution for `call`, or claims one if absent."
  @spec fetch_or_claim(State.t(), Message.ToolCall.t()) :: {execution(), State.t()}
  def fetch_or_claim(
        %State{phase: %{turn: %Turn{executions: %__MODULE__{active: active}}}} = state,
        %Message.ToolCall{id: call_id} = call
      ) do
    case Map.fetch(active, key(call_id)) do
      {:ok, exec} -> {exec, state}
      :error -> resolve_for_tool_request(state, call, nil)
    end
  end

  def fetch_or_claim(state, call), do: resolve_for_tool_request(state, call, nil)

  @doc "Marks an active execution as persisted so repeated approvals or joined requests do not duplicate its Store entry."
  @spec mark_persisted(State.t(), String.t(), String.t() | nil) :: State.t()
  def mark_persisted(state, call_id, origin_call_id \\ nil)

  def mark_persisted(
        %State{phase: %{turn: %Turn{executions: %__MODULE__{active: active} = execs}}} = state,
        call_id,
        origin_call_id
      ) do
    active =
      active
      |> mark_active_persisted(key(call_id))
      |> then(
        &if(is_binary(origin_call_id),
          do: mark_active_persisted(&1, key(origin_call_id)),
          else: &1
        )
      )

    put_execs(state, %{execs | active: active})
  end

  def mark_persisted(state, _call_id, _origin_call_id), do: state

  defp mark_active_persisted(active, k) do
    case Map.fetch(active, k) do
      {:ok, exec} -> Map.put(active, k, %{exec | persist?: false})
      :error -> active
    end
  end

  @doc "Marks a Helyx-executed call completed, records its expected result digest, and persists completion for unmapped calls."
  @spec complete(State.t(), String.t(), term()) :: State.t()
  def complete(
        %State{phase: %{turn: %Turn{id: turn_id, executions: %__MODULE__{} = execs}}} = state,
        call_id,
        result
      ) do
    k = key(call_id)
    {exec, active} = Map.pop(execs.active, k)
    origin_id = exec && Map.get(exec, :origin_call_id)
    active = if is_binary(origin_id), do: Map.delete(active, key(origin_id)), else: active
    echo_id = origin_id || call_id

    execs =
      %{execs | active: active}
      |> maybe_put_pending_digest(echo_id, result)

    state = put_execs(state, execs)

    case exec do
      %{unmapped?: true, execution_id: exec_id} ->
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
  `assistant` is persisted, writing `"tool_execution"` binding entries so resume
  and fork preserve the original `"x:..."` IDs in exact FIFO order.
  """
  @spec bind_assistant(State.t(), Message.t()) :: State.t()
  def bind_assistant(
        %State{phase: %{turn: %Turn{id: turn_id, executions: %__MODULE__{}}}} = state,
        %Message{role: :assistant, id: msg_id, content: content}
      )
      when is_binary(msg_id) do
    calls = Enum.with_index(for %Message.ToolCall{} = c <- content, do: c)

    Enum.reduce(calls, state, fn {call, place}, acc ->
      case pop_unmapped(acc, turn_id, call.id) do
        {nil, acc} ->
          acc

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
          put_execs(acc, %{execs | bindings: Map.put(execs.bindings, {msg_id, place}, exec_id)})
      end
    end)
  end

  def bind_assistant(state, _assistant), do: state

  @doc """
  Validates an incoming provider `tool_result` against stale/duplicate replies and
  returns `{:ok, execution_id, updated_state}` or `:reject`.
  """
  @spec accept_result(
          State.t(),
          String.t(),
          String.t() | :unjoined | nil,
          term(),
          String.t() | nil,
          non_neg_integer()
        ) :: {:ok, String.t() | nil, State.t()} | :reject
  def accept_result(
        %State{phase: %{turn: %Turn{id: turn_id, executions: %__MODULE__{}}}} = state,
        call_id,
        :unjoined,
        result,
        msg_id,
        place
      ) do
    state = persist_unjoined_slot(state, turn_id, call_id, msg_id, place)
    execs = state.phase.turn.executions
    k = key(call_id)

    execs =
      execs
      |> record_closed_digest(k, result)
      |> clear_slot(k, msg_id, place)

    {:ok, nil, put_execs(state, execs)}
  end

  def accept_result(
        %State{phase: %{turn: %Turn{id: turn_id, executions: %__MODULE__{} = execs}}} = state,
        call_id,
        explicit_exec_id,
        result,
        msg_id,
        place
      ) do
    k = key(call_id)

    if stale_duplicate?(execs, k, result) do
      :reject
    else
      {exec_id, state} = resolve_for_result(state, turn_id, call_id, msg_id, place)

      if is_binary(explicit_exec_id) and explicit_exec_id != exec_id do
        :reject
      else
        execs =
          state.phase.turn.executions
          |> record_closed_digest(k, result)
          |> clear_slot(k, msg_id, place)

        {:ok, exec_id, put_execs(state, execs)}
      end
    end
  end

  def accept_result(state, _call_id, :unjoined, _result, _msg_id, _place), do: {:ok, nil, state}

  def accept_result(state, _call_id, explicit_exec_id, _result, msg_id, place) do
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
    {exec_id, state} = resolve_for_result(state, turn_id, call_id, msg_id, place)
    execs = clear_slot(state.phase.turn.executions, key(call_id), msg_id, place)
    {exec_id, put_execs(state, execs)}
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

  defp resolve_slot(state, turn, execs, lookup_id, origin_call_id) do
    case Transcript.resolve_call(
           state.transcript,
           turn.partial,
           turn.message_id,
           lookup_id,
           execs.claimed
         ) do
      {:persisted, exec_id, msg_id, place} ->
        exec = %{
          execution_id: exec_id,
          message_id: msg_id,
          position: place,
          persist?: false,
          unmapped?: false,
          origin_call_id: origin_call_id
        }

        {exec, %{execs | claimed: MapSet.put(execs.claimed, {msg_id, place})}}

      {:partial, exec_id, msg_id, place} ->
        exec = %{
          execution_id: exec_id,
          message_id: msg_id,
          position: place,
          persist?: true,
          unmapped?: false,
          origin_call_id: origin_call_id
        }

        {exec, %{execs | claimed: MapSet.put(execs.claimed, {msg_id, place})}}

      :unmapped ->
        exec_id = "x:" <> Id.new()

        exec = %{
          execution_id: exec_id,
          message_id: nil,
          position: nil,
          persist?: true,
          unmapped?: true,
          origin_call_id: origin_call_id
        }

        execs = push_unmapped(execs, key(lookup_id), exec_id)
        {exec, execs}
    end
  end

  defp resolve_for_result(state, turn_id, call_id, msg_id, place) do
    execs = state.phase.turn.executions

    case Map.fetch(execs.bindings, {msg_id, place}) do
      {:ok, id} ->
        {id, state}

      :error ->
        case pop_unmapped(state, turn_id, call_id) do
          {id, state} when is_binary(id) ->
            {id, state}

          {nil, state} ->
            {if(is_binary(msg_id), do: Transcript.execution_id(msg_id, place)), state}
        end
    end
  end

  defp push_unmapped(%__MODULE__{} = execs, k, exec_id) do
    q = Map.get(execs.unmapped, k, :queue.new())
    unmapped = Map.put(execs.unmapped, k, :queue.in(exec_id, q))
    order = :queue.in({k, exec_id}, execs.unmapped_order)

    evict_unmapped(%{
      execs
      | unmapped: unmapped,
        unmapped_order: order,
        unmapped_count: execs.unmapped_count + 1
    })
  end

  defp evict_unmapped(%__MODULE__{unmapped_count: count} = execs) when count <= @max_unmapped,
    do: execs

  defp evict_unmapped(%__MODULE__{unmapped_order: order} = execs) do
    case :queue.out(order) do
      {{:value, {old_k, old_id}}, rest} ->
        case remove_from_key_queue(execs.unmapped, old_k, old_id) do
          {:removed, unmapped} ->
            evict_unmapped(%{
              execs
              | unmapped: unmapped,
                unmapped_order: rest,
                unmapped_count: execs.unmapped_count - 1,
                unmapped_overflow?: true
            })

          :missing ->
            evict_unmapped(%{execs | unmapped_order: rest})
        end

      {:empty, rest} ->
        %{execs | unmapped_order: rest, unmapped_count: 0}
    end
  end

  defp remove_from_key_queue(unmapped, k, target_id) do
    with {:ok, q} <- Map.fetch(unmapped, k),
         {{:value, ^target_id}, rest} <- :queue.out(q) do
      updated =
        if :queue.is_empty(rest), do: Map.delete(unmapped, k), else: Map.put(unmapped, k, rest)

      {:removed, updated}
    else
      _other -> :missing
    end
  end

  defp pop_unmapped(
         %State{phase: %{turn: %Turn{executions: %__MODULE__{} = execs}}, save: save} = state,
         turn_id,
         call_id
       ) do
    k = key(call_id)

    case pop_unmapped_in_mem(execs, k) do
      {exec_id, execs} when is_binary(exec_id) ->
        {exec_id, put_execs(state, execs)}

      nil ->
        {find_overflow_unmapped(execs.unmapped_overflow?, save, turn_id, call_id), state}
    end
  end

  defp pop_unmapped_in_mem(%__MODULE__{unmapped: unmapped} = execs, k) do
    with {:ok, q} <- Map.fetch(unmapped, k),
         {{:value, exec_id}, rest} <- :queue.out(q) do
      unmapped =
        if :queue.is_empty(rest), do: Map.delete(unmapped, k), else: Map.put(unmapped, k, rest)

      order = prune_unmapped_order(execs.unmapped_order, unmapped)

      {exec_id,
       %{
         execs
         | unmapped: unmapped,
           unmapped_order: order,
           unmapped_count: max(execs.unmapped_count - 1, 0)
       }}
    else
      _other -> nil
    end
  end

  defp prune_unmapped_order(order, unmapped) do
    case :queue.out(order) do
      {{:value, {k, id}}, rest} ->
        if head_matches?(unmapped, k, id), do: order, else: prune_unmapped_order(rest, unmapped)

      {:empty, rest} ->
        rest
    end
  end

  defp head_matches?(unmapped, k, id) do
    case Map.fetch(unmapped, k) do
      {:ok, q} -> match?({:value, ^id}, :queue.peek(q))
      :error -> false
    end
  end

  defp find_overflow_unmapped(
         true,
         {:saving, %Store{store: store, session_id: sid}},
         turn_id,
         call_id
       ),
       do: Store.find_unmapped_tool_execution(store, sid, turn_id, call_id)

  defp find_overflow_unmapped(_overflow?, _save, _turn_id, _call_id), do: nil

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

  defp maybe_put_pending_digest(%__MODULE__{} = execs, call_id, result) do
    k = key(call_id)
    digests = result_digests(result)
    is_new? = not is_map_key(execs.pending_digests, k)
    order = if is_new?, do: :queue.in(k, execs.pending_order), else: execs.pending_order
    pending = Map.put(execs.pending_digests, k, digests)
    {pending, order} = evict_bounded_map(pending, order)
    %{execs | pending_digests: pending, pending_order: order}
  end

  # Reject a reply matching a previously closed execution when a new execution for the
  # same call_id is still running OR completed with a different result.
  defp stale_duplicate?(%__MODULE__{} = execs, k, result) do
    case Map.fetch(execs.closed_digests, k) do
      {:ok, closed} ->
        incoming = result_digests(result)

        if MapSet.disjoint?(incoming, closed) do
          false
        else
          is_map_key(execs.active, k) or
            (match?({:ok, pending} when not is_nil(pending), Map.fetch(execs.pending_digests, k)) and
               MapSet.disjoint?(incoming, Map.fetch!(execs.pending_digests, k)))
        end

      :error ->
        false
    end
  end

  defp record_closed_digest(%__MODULE__{} = execs, k, result) do
    digests = result_digests(result)
    existing = Map.get(execs.closed_digests, k, MapSet.new())
    merged = cap_digests(MapSet.union(existing, digests))
    is_new? = not is_map_key(execs.closed_digests, k)
    order = if is_new?, do: :queue.in(k, execs.closed_order), else: execs.closed_order
    closed = Map.put(execs.closed_digests, k, merged)
    {closed, order} = evict_bounded_map(closed, order)
    %{execs | closed_digests: closed, closed_order: order}
  end

  defp evict_bounded_map(map, order) when map_size(map) <= @max_digest_keys, do: {map, order}

  defp evict_bounded_map(map, order) do
    case :queue.out(order) do
      {{:value, old_k}, rest} -> evict_bounded_map(Map.delete(map, old_k), rest)
      {:empty, rest} -> {map, rest}
    end
  end

  defp cap_digests(set) do
    if MapSet.size(set) <= @max_digests_per_key,
      do: set,
      else: set |> Enum.take(@max_digests_per_key) |> MapSet.new()
  end

  defp clear_slot(%__MODULE__{} = execs, k, msg_id, place) do
    slot = {msg_id, place}

    %{
      execs
      | active: Map.delete(execs.active, k),
        pending_digests: Map.delete(execs.pending_digests, k),
        claimed: MapSet.delete(execs.claimed, slot),
        bindings: Map.delete(execs.bindings, slot)
    }
  end

  defp result_digests({status, content, _blocks}), do: result_digests({status, content})

  defp result_digests({status, content}) do
    norm_status = if status == :ok, do: :ok, else: :error
    exact = :crypto.hash(:sha256, :erlang.term_to_binary({norm_status, content}))

    if is_list(content) do
      rendered =
        :crypto.hash(
          :sha256,
          :erlang.term_to_binary({norm_status, Message.Content.render_blocks(content)})
        )

      MapSet.new([exact, rendered])
    else
      MapSet.new([exact])
    end
  end

  defp result_digests(other),
    do: MapSet.new([:crypto.hash(:sha256, :erlang.term_to_binary(other))])

  defp key(call_id) when is_binary(call_id), do: :crypto.hash(:sha256, call_id)

  defp put_execs(%State{phase: %{turn: %Turn{} = turn} = phase} = state, execs),
    do: %{state | phase: %{phase | turn: %{turn | executions: execs}}}
end
