defmodule Helyx.Session.Server.Executions do
  @moduledoc false
  # Per-turn durable execution ID state:
  # - reserves {message_id, position} slots so duplicate provider call_ids get distinct IDs
  # - tracks unmapped ("x:...") executions in a bounded, SHA-256-keyed FIFO (<= 256 entries,
  #   falling back to Store lookup if overflowed) and binds them to assistant messages before
  #   persistence so resume and fork keep the original ID
  # - tracks completed result digests to reject stale duplicate replies for reused call_ids
  # - tracks unjoined synthetic "mcp_..." tool names so unjoined harness echoes do not
  #   fabricate contradicting derived IDs

  alias Helyx.{Message, Store}
  alias Helyx.Session.{Id, Transcript, Turn}
  alias Helyx.Session.Server.{Records, State}

  @max_unmapped 256
  @max_closed_keys 256
  @max_digests_per_key 8
  @max_unjoined_tools 256

  defstruct active: %{},
            unmapped: %{},
            unmapped_order: :queue.new(),
            unmapped_overflow?: false,
            claimed: MapSet.new(),
            bindings: %{},
            closed_digests: %{},
            closed_order: :queue.new(),
            pending_digests: %{},
            unjoined_mcp_tools: MapSet.new()

  @type execution :: %{
          execution_id: String.t(),
          message_id: String.t() | nil,
          position: non_neg_integer() | nil,
          persist?: boolean(),
          unmapped?: boolean()
        }

  @type t :: %__MODULE__{
          active: %{binary() => execution()},
          unmapped: %{binary() => String.t()},
          unmapped_order: :queue.queue(binary()),
          unmapped_overflow?: boolean(),
          claimed: MapSet.t({String.t(), non_neg_integer()}),
          bindings: %{{String.t(), non_neg_integer()} => String.t()},
          closed_digests: %{binary() => MapSet.t(binary())},
          closed_order: :queue.queue(binary()),
          pending_digests: %{binary() => MapSet.t(binary())},
          unjoined_mcp_tools: MapSet.t(String.t())
        }

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Resolves and claims an execution identity for `call`, updating turn state."
  @spec resolve_and_claim(State.t(), Message.ToolCall.t()) :: {execution(), State.t()}
  def resolve_and_claim(
        %State{phase: %{turn: %Turn{executions: %__MODULE__{} = execs} = turn}} = state,
        %Message.ToolCall{id: call_id, name: tool_name}
      ) do
    key = key(call_id)

    {execution, execs} =
      case Transcript.resolve_call(
             state.transcript,
             turn.partial,
             turn.message_id,
             call_id,
             execs.claimed
           ) do
        {:persisted, exec_id, msg_id, place} ->
          exec = %{
            execution_id: exec_id,
            message_id: msg_id,
            position: place,
            persist?: false,
            unmapped?: false
          }

          {exec, %{execs | claimed: MapSet.put(execs.claimed, {msg_id, place})}}

        {:partial, exec_id, msg_id, place} ->
          exec = %{
            execution_id: exec_id,
            message_id: msg_id,
            position: place,
            persist?: true,
            unmapped?: false
          }

          {exec, %{execs | claimed: MapSet.put(execs.claimed, {msg_id, place})}}

        :unmapped ->
          exec_id = "x:" <> Id.new()

          exec = %{
            execution_id: exec_id,
            message_id: nil,
            position: nil,
            persist?: true,
            unmapped?: true
          }

          execs =
            execs
            |> put_unmapped(key, exec_id)
            |> maybe_record_unjoined_mcp(call_id, tool_name)

          {exec, execs}
      end

    execs = %{execs | active: Map.put(execs.active, key, execution)}
    {execution, put_execs(state, execs)}
  end

  def resolve_and_claim(state, _call) do
    exec = %{
      execution_id: "x:" <> Id.new(),
      message_id: nil,
      position: nil,
      persist?: true,
      unmapped?: true
    }

    {exec, state}
  end

  @doc "Returns the active claimed execution for `call`, or resolves one if absent."
  @spec fetch_or_claim(State.t(), Message.ToolCall.t()) :: {execution(), State.t()}
  def fetch_or_claim(
        %State{phase: %{turn: %Turn{executions: %__MODULE__{active: active}}}} = state,
        %Message.ToolCall{id: call_id} = call
      ) do
    case Map.fetch(active, key(call_id)) do
      {:ok, exec} -> {exec, state}
      :error -> resolve_and_claim(state, call)
    end
  end

  def fetch_or_claim(state, call), do: resolve_and_claim(state, call)

  @doc "Marks a Helyx-executed call completed, records its expected result digest, and persists completion for unmapped calls."
  @spec complete(State.t(), String.t(), term()) :: State.t()
  def complete(
        %State{phase: %{turn: %Turn{id: turn_id, executions: %__MODULE__{} = execs}}} = state,
        call_id,
        result
      ) do
    k = key(call_id)
    {exec, active} = Map.pop(execs.active, k)
    pending = Map.put(execs.pending_digests, k, result_digests(result))
    state = put_execs(state, %{execs | active: active, pending_digests: pending})

    case exec do
      %{unmapped?: true, execution_id: exec_id} ->
        Records.tool_execution(state, %{
          "type" => "tool_execution",
          "execution_id" => exec_id,
          "turn_id" => turn_id,
          "call_id" => call_id,
          "tool" => "",
          "status" => result_status(result)
        })

      _other ->
        state
    end
  end

  def complete(state, _call_id, _result), do: state

  @doc """
  Binds any unmapped executions matching ToolCalls in `assistant` BEFORE `assistant`
  is persisted, writing `"tool_execution"` binding entries so both resume and fork
  preserve the original `"x:..."` IDs.
  """
  @spec bind_assistant(State.t(), Message.t()) :: State.t()
  def bind_assistant(
        %State{phase: %{turn: %Turn{id: turn_id, executions: %__MODULE__{}}}} = state,
        %Message{role: :assistant, id: msg_id, content: content}
      )
      when is_binary(msg_id) do
    calls = Enum.with_index(for %Message.ToolCall{} = c <- content, do: c)

    Enum.reduce(calls, state, fn {call, place}, acc ->
      case lookup_unmapped(acc, turn_id, call.id) do
        nil ->
          acc

        exec_id ->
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
          k = key(call.id)

          put_execs(acc, %{
            execs
            | unmapped: Map.delete(execs.unmapped, k),
              bindings: Map.put(execs.bindings, {msg_id, place}, exec_id)
          })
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
          String.t() | nil,
          term(),
          String.t() | nil,
          non_neg_integer(),
          String.t()
        ) :: {:ok, String.t() | nil, State.t()} | :reject
  def accept_result(
        %State{phase: %{turn: %Turn{id: turn_id, executions: %__MODULE__{} = execs}}} = state,
        call_id,
        explicit_exec_id,
        result,
        msg_id,
        place,
        call_name
      ) do
    exec_id = resolve_for_result(state, turn_id, call_id, msg_id, place, call_name)
    k = key(call_id)

    cond do
      is_binary(explicit_exec_id) and explicit_exec_id != exec_id ->
        :reject

      stale_duplicate?(execs, k, result) ->
        :reject

      true ->
        execs =
          execs
          |> record_closed_digest(k, result)
          |> clear_slot(k, msg_id, place)

        {:ok, exec_id, put_execs(state, execs)}
    end
  end

  def accept_result(state, _call_id, explicit_exec_id, _result, msg_id, place, _call_name) do
    exec_id = if is_binary(msg_id), do: Transcript.execution_id(msg_id, place)

    if is_binary(explicit_exec_id) and explicit_exec_id != exec_id,
      do: :reject,
      else: {:ok, exec_id, state}
  end

  @doc "Resolves and clears the execution ID for an aborted open call."
  @spec consume_abort(State.t(), String.t(), String.t() | nil, non_neg_integer(), String.t()) ::
          {String.t() | nil, State.t()}
  def consume_abort(
        %State{phase: %{turn: %Turn{id: turn_id, executions: %__MODULE__{} = execs}}} = state,
        call_id,
        msg_id,
        place,
        call_name
      ) do
    exec_id = resolve_for_result(state, turn_id, call_id, msg_id, place, call_name)
    execs = clear_slot(execs, key(call_id), msg_id, place)
    {exec_id, put_execs(state, execs)}
  end

  def consume_abort(state, _call_id, msg_id, place, _call_name) do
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

  @doc "True when `call_name` matches a tool run via an unjoined synthetic `mcp_` call."
  @spec unjoined_mcp_call?(String.t(), MapSet.t(String.t())) :: boolean()
  def unjoined_mcp_call?(call_name, unjoined_tools)
      when is_binary(call_name) and is_struct(unjoined_tools, MapSet) do
    MapSet.size(unjoined_tools) > 0 and
      Enum.any?(unjoined_tools, fn tool ->
        call_name == tool or
          call_name == "mcp__helyx__" <> tool or
          call_name == "helyx:" <> tool or
          call_name == "helyx/" <> tool
      end)
  end

  def unjoined_mcp_call?(_call_name, _unjoined_tools), do: false

  defp resolve_for_result(state, turn_id, call_id, msg_id, place, call_name) do
    execs = state.phase.turn.executions

    Map.get(execs.bindings, {msg_id, place}) ||
      lookup_unmapped(state, turn_id, call_id) ||
      default_result_exec_id(call_name, execs.unjoined_mcp_tools, msg_id, place)
  end

  defp default_result_exec_id(call_name, unjoined_tools, msg_id, place) do
    if unjoined_mcp_call?(call_name, unjoined_tools) or not is_binary(msg_id),
      do: nil,
      else: Transcript.execution_id(msg_id, place)
  end

  defp lookup_unmapped(
         %State{phase: %{turn: %Turn{executions: %__MODULE__{} = execs}}, save: save},
         turn_id,
         call_id
       ) do
    case Map.fetch(execs.unmapped, key(call_id)) do
      {:ok, id} ->
        id

      :error ->
        case {execs.unmapped_overflow?, save} do
          {true, {:saving, %Store{store: store, session_id: sid}}} ->
            Store.find_tool_execution(store, sid, turn_id, call_id)

          _other ->
            nil
        end
    end
  end

  defp put_unmapped(%__MODULE__{} = execs, k, exec_id) do
    execs =
      if is_map_key(execs.unmapped, k) do
        %{execs | unmapped: Map.put(execs.unmapped, k, exec_id)}
      else
        order = :queue.in(k, execs.unmapped_order)
        unmapped = Map.put(execs.unmapped, k, exec_id)
        evict_unmapped(%{execs | unmapped: unmapped, unmapped_order: order})
      end

    execs
  end

  defp evict_unmapped(%__MODULE__{unmapped: unmapped} = execs)
       when map_size(unmapped) <= @max_unmapped,
       do: execs

  defp evict_unmapped(%__MODULE__{unmapped: unmapped, unmapped_order: order} = execs) do
    case :queue.out(order) do
      {{:value, old_k}, rest} ->
        overflow? = execs.unmapped_overflow? or is_map_key(unmapped, old_k)

        evict_unmapped(%{
          execs
          | unmapped: Map.delete(unmapped, old_k),
            unmapped_order: rest,
            unmapped_overflow?: overflow?
        })

      {:empty, rest} ->
        %{execs | unmapped_order: rest}
    end
  end

  defp maybe_record_unjoined_mcp(
         %__MODULE__{unjoined_mcp_tools: tools} = execs,
         "mcp_" <> _,
         name
       )
       when is_binary(name) do
    if MapSet.size(tools) < @max_unjoined_tools,
      do: %{execs | unjoined_mcp_tools: MapSet.put(tools, name)},
      else: execs
  end

  defp maybe_record_unjoined_mcp(execs, _call_id, _name), do: execs

  defp stale_duplicate?(%__MODULE__{} = execs, k, result) do
    with {:ok, pending} <- Map.fetch(execs.pending_digests, k),
         {:ok, closed} <- Map.fetch(execs.closed_digests, k) do
      incoming = result_digests(result)
      MapSet.disjoint?(incoming, pending) and not MapSet.disjoint?(incoming, closed)
    else
      :error -> false
    end
  end

  defp record_closed_digest(%__MODULE__{} = execs, k, result) do
    digests = result_digests(result)
    existing = Map.get(execs.closed_digests, k, MapSet.new())
    merged = cap_digests(MapSet.union(existing, digests))
    is_new? = not is_map_key(execs.closed_digests, k)

    order = if is_new?, do: :queue.in(k, execs.closed_order), else: execs.closed_order
    closed = Map.put(execs.closed_digests, k, merged)
    evict_closed(%{execs | closed_digests: closed, closed_order: order})
  end

  defp cap_digests(set) do
    if MapSet.size(set) <= @max_digests_per_key,
      do: set,
      else: set |> Enum.take(@max_digests_per_key) |> MapSet.new()
  end

  defp evict_closed(%__MODULE__{closed_digests: closed} = execs)
       when map_size(closed) <= @max_closed_keys,
       do: execs

  defp evict_closed(%__MODULE__{closed_digests: closed, closed_order: order} = execs) do
    case :queue.out(order) do
      {{:value, old_k}, rest} ->
        evict_closed(%{
          execs
          | closed_digests: Map.delete(closed, old_k),
            closed_order: rest
        })

      {:empty, rest} ->
        %{execs | closed_order: rest}
    end
  end

  defp clear_slot(%__MODULE__{} = execs, k, msg_id, place) do
    slot = {msg_id, place}

    %{
      execs
      | active: Map.delete(execs.active, k),
        unmapped: Map.delete(execs.unmapped, k),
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
