defmodule Helyx.Provider.Loop do
  @moduledoc """
  Implements `Helyx.Provider` callbacks for stateless model providers running
  one model call at a time.

  A model provider implements `stream/3` and adds `use Helyx.Provider.Loop`,
  which defines `init/3`, `request/3`, `info/2`, and `native_tools?/0`
  (`false`). Each model call runs in a linked Task so the provider process stays
  responsive to steers and interrupts. Holds no handles, answers `:compact`
  with `:unsupported`, and enforces no model-call timeout (the user aborts it).

  `stream/3` returns an enumerable of stream events for one model call:

    * `{:text_delta, binary}`, `{:thinking_delta, binary}` – text or thinking delta
    * `{:tool_call, Helyx.Message.ToolCall.t()}` – one complete tool call
    * `{:done, %{stop_reason: stop_reason, usage: Helyx.Usage.t() | nil}}` – call finished
    * `{:error, term}` – call failed

  `opts` carries `:core`, `:session_id`, `:turn_id`, `:cwd`, `:provider_id`,
  and `:max_output_tokens` (providers supporting it define
  `max_output_tokens?/0`). Any other event or duplicate call id stops the
  provider process with `{:bad_stream_event, event}`. Streams exceeding 10,000
  queued messages fail with `{:error, {:provider_behind, length, 10_000}}`.
  """

  alias Helyx.Message
  alias Helyx.Session.Stream

  @callback stream(model :: String.t(), context :: Helyx.Context.t(), opts :: keyword()) ::
              {:ok, Enumerable.t()} | {:error, term()}

  @enforce_keys [:provider, :model, :opts]
  defstruct [
    :provider,
    :model,
    :opts,
    :usage,
    phase: :idle,
    lost?: false,
    steers: []
  ]

  @doc false
  defmacro __using__(_opts) do
    quote do
      @behaviour Helyx.Provider
      @behaviour Helyx.Provider.Loop

      @impl Helyx.Provider
      def native_tools?, do: false
      defoverridable native_tools?: 0

      @impl Helyx.Provider
      def suspendable?, do: true
      defoverridable suspendable?: 0

      @impl Helyx.Provider
      def init(model, _tools, opts), do: {:ok, Helyx.Provider.Loop.new(__MODULE__, model, opts)}

      @impl Helyx.Provider
      defdelegate request(request, from, state), to: Helyx.Provider.Loop

      @impl Helyx.Provider
      defdelegate info(message, state), to: Helyx.Provider.Loop
    end
  end

  @doc "Whether `module` is a model provider of this helper."
  @spec loop?(module()) :: boolean()
  def loop?(module) when is_atom(module) do
    Code.ensure_loaded?(module) and
      __MODULE__ in List.flatten(Keyword.get_values(module.module_info(:attributes), :behaviour))
  rescue
    UndefinedFunctionError -> false
    ArgumentError -> false
  end

  @doc "The state of a provider process of `provider`, from the `init/3` arguments."
  @spec new(module(), String.t(), keyword()) :: %__MODULE__{}
  def new(provider, model, opts),
    do: %__MODULE__{
      provider: provider,
      model: model,
      opts:
        Keyword.take(
          opts,
          ~w(core session_id cwd max_output_tokens provider_id content_resolver supports_images)a
        )
    }

  @doc "The `request/3` callback of `Helyx.Provider`."
  @spec request(Helyx.Provider.request(), Helyx.Provider.from(), %__MODULE__{}) ::
          {:ok, [Helyx.Provider.action()], %__MODULE__{}}
  # Accepts a new turn from :context if the session timed out waiting for context.
  def request({:turn, turn_id, context}, from, %{phase: :idle} = state),
    do: {:ok, [{:reply, from, :ok}], model_call(%{state | steers: []}, context, turn_id)}

  def request({:turn, turn_id, context}, from, %{phase: {:context, _}} = state),
    do: {:ok, [{:reply, from, :ok}], model_call(%{state | steers: []}, context, turn_id)}

  def request({:steer, turn_id, steer_id, _text}, from, state) do
    if live?(state.phase, turn_id),
      do: {:ok, [{:reply, from, :ok}], %{state | steers: state.steers ++ [steer_id]}},
      else: {:ok, [{:reply, from, :rejected}], state}
  end

  # Reply :ok only after the model Task has exited.
  def request({:interrupt, turn_id}, from, state) do
    if live?(state.phase, turn_id),
      do: {:ok, [{:reply, from, :ok}], stop(state)},
      else: {:ok, [{:reply, from, :ok}], state}
  end

  def request(
        {:tool_result, turn_id, id, exec_id, result},
        from,
        %{phase: {:results, turn_id, calls}} = state
      ) do
    calls =
      Enum.map(calls, fn
        {%Message.ToolCall{id: ^id} = call, nil} -> {call, {exec_id, result}}
        entry -> entry
      end)

    send_ready([{:reply, from, :ok}], turn_id, calls, state)
  end

  def request(
        {:tool_suspended, turn_id, id},
        from,
        %{phase: {:results, turn_id, calls}} = state
      ) do
    calls =
      Enum.map(calls, fn
        {%Message.ToolCall{id: ^id} = call, nil} -> {call, :suspended}
        entry -> entry
      end)

    send_ready([{:reply, from, :ok}], turn_id, calls, state)
  end

  def request({:tool_suspended, _turn_id, _id}, from, state),
    do: {:ok, [{:reply, from, :ok}], state}

  def request({:context, turn_id, result}, from, %{phase: {:context, turn_id}} = state) do
    case result do
      # Flush queued steers before sending the model a context.
      {:ok, _context} when state.steers != [] ->
        request_context([{:reply, from, :ok}], turn_id, state)

      {:ok, context} ->
        {:ok, [{:reply, from, :ok}], model_call(state, context, turn_id)}

      {:error, _} = error ->
        {:ok, [{:reply, from, :ok}, {:event, turn_id, error}], end_turn(state)}
    end
  end

  def request({:compact, _turn_id, _instructions}, from, state),
    do: {:ok, [{:reply, from, :unsupported}], state}

  # In-flight answers arriving after the turn ended.
  def request({:tool_result, _turn_id, _id, _exec_id, _result}, from, %{phase: :idle} = state),
    do: {:ok, [{:reply, from, :ok}], state}

  def request({:context, _turn_id, _result}, from, %{phase: :idle} = state),
    do: {:ok, [{:reply, from, :ok}], state}

  def request({:approval, _turn_id, _approval_id, _answer}, from, state),
    do: {:ok, [{:reply, from, :ok}], state}

  def request(request, from, state) when request in [:close, :idle_close],
    do: {:ok, [{:reply, from, :ok}], state}

  defp live?({:calling, turn, _, _, _}, turn), do: true
  defp live?({:results, turn, _}, turn), do: true
  defp live?({:context, turn}, turn), do: true
  defp live?(_phase, _turn), do: false

  @doc "The `info/2` callback of `Helyx.Provider`."
  @spec info(term(), %__MODULE__{}) :: {:ok, [Helyx.Provider.action()], %__MODULE__{}}
  def info({__MODULE__, pid, event}, %{phase: {:calling, _, %Task{pid: pid}, _, _}} = state),
    do: event(event, state)

  def info({ref, result}, %{phase: {:calling, _, %Task{ref: ref}, _, _}} = state) do
    Process.demonitor(ref, [:flush])
    terminal(result, state)
  end

  # Catches :normal exit signals that bypass run/5's catch and link.
  def info(
        {:DOWN, ref, :process, _, reason},
        %{phase: {:calling, _, %Task{ref: ref}, _, _}} = state
      ),
      do: terminal({:failed, reason}, state)

  def info(_message, state), do: {:ok, [], state}

  defp event({:tool_call, %Message.ToolCall{} = call}, state), do: call(call, state)

  defp event(
         {tag, _} = event,
         %{phase: {:calling, turn, task, _, calls}} = state
       )
       when tag in [:text_delta, :thinking_delta],
       do: {:ok, [{:event, turn, event}], %{state | phase: {:calling, turn, task, true, calls}}}

  defp event(event, _state), do: bad(event)

  # Duplicate call ids break result matching; redact arguments in exit reason.
  defp call(call, %{phase: {:calling, turn, task, _, calls}} = state) do
    if Enum.any?(calls, fn {%{id: id}, _} -> id == call.id end),
      do: bad({:tool_call, %{call | arguments: %{}}})

    phase = {:calling, turn, task, true, calls ++ [{call, nil}]}
    {:ok, [{:event, turn, {:tool_call, call}}], %{state | phase: phase}}
  end

  defp bad(event), do: exit({:shutdown, {:bad_stream_event, event}})

  # Pass invalid usage through so Core rejects the done event.
  defp terminal({:done, %{stop_reason: _, usage: usage} = fields} = done, state) do
    if usage == nil or Helyx.Usage.valid?(usage),
      do: called(fields, state),
      else: finish(done, state)
  end

  defp terminal({:failed, reason}, state), do: terminal({:error, {:task_exit, reason}}, state)
  defp terminal(:stream_ended, state), do: terminal({:error, :stream_ended}, state)
  defp terminal({:error, _} = error, state), do: finish(error, %{state | lost?: true})
  defp terminal({:done, _} = done, state), do: finish(done, state)

  defp called(
         %{stop_reason: stop, usage: usage} = fields,
         %{phase: {:calling, turn, _, content?, calls}} = state
       ) do
    usage = state.usage |> join(usage) |> lose(state.lost?)
    done = {:done, %{fields | usage: usage}}
    message_end = {:event, turn, {:message_end, stop, usage}}
    state = %{state | usage: nil, lost?: state.lost? and usage == nil}

    # Never execute tool calls from a reply truncated at max_tokens.
    cond do
      calls == [] and state.steers == [] ->
        finish(done, state)

      stop == :max_tokens and calls != [] ->
        cut = {:error, Stream.not_run("the reply was cut at the token limit")}
        calls = for {call, _} <- calls, do: {call, {nil, cut}}
        send_ready([message_end], turn, calls, state)

      content? ->
        dispatch([message_end], turn, calls, state)

      true ->
        dispatch([], turn, calls, %{state | usage: usage})
    end
  end

  defp join(nil, usage), do: usage
  defp join(kept, nil), do: kept
  defp join(kept, usage), do: Helyx.Usage.add(kept, usage)

  defp lose(%Helyx.Usage{} = usage, true), do: Helyx.Usage.unpriced(usage)
  defp lose(usage, _lost?), do: usage

  defp finish(terminal, %{phase: {:calling, turn, _, _, _}} = state),
    do: {:ok, [{:event, turn, terminal}], end_turn(state)}

  defp dispatch(actions, turn, calls, state) do
    requests =
      for {call, _} <- calls,
          do: {:event, turn, {:tool_request, call.id, call.name, call.arguments}}

    send_ready(actions ++ requests, turn, calls, state)
  end

  defp send_ready(actions, turn, calls, state) do
    if Enum.any?(calls, &match?({_, :suspended}, &1)) do
      send_ready_suspended(actions, turn, calls, state)
    else
      {done, open} = Enum.split_while(calls, fn {_, result} -> result != nil end)
      results = Enum.map(done, &result_event(turn, &1))
      state = %{state | phase: {:results, turn, open}}

      if open == [],
        do: request_context(actions ++ results, turn, state),
        else: {:ok, actions ++ results, state}
    end
  end

  defp send_ready_suspended(actions, turn, calls, state) do
    {done, rest} = Enum.split_with(calls, &match?({_, {_exec_id, _result}}, &1))
    results = Enum.map(done, &result_event(turn, &1))

    if Enum.any?(rest, &match?({_, nil}, &1)) do
      {:ok, actions ++ results, %{state | phase: {:results, turn, rest}}}
    else
      {:ok, actions ++ results ++ [{:event, turn, :suspended}], end_turn(state)}
    end
  end

  defp result_event(turn, {call, {exec_id, result}}) do
    if is_binary(exec_id),
      do: {:event, turn, {:tool_result, call.id, exec_id, result}},
      else: {:event, turn, {:tool_result, call.id, result}}
  end

  defp request_context(actions, turn, state) do
    steers = for id <- state.steers, do: {:event, turn, {:user_message, id}}

    {:ok, actions ++ steers ++ [{:need_context, turn}],
     %{state | phase: {:context, turn}, steers: []}}
  end

  defp end_turn(state), do: %{state | phase: :idle, steers: []}

  # Task.shutdown/2 kills and flushes :DOWN; stale events are dropped by pid in info/2.
  defp stop(%{phase: {:calling, _, task, _, _}} = state) do
    Task.shutdown(task, :brutal_kill)
    %{state | phase: :idle, steers: [], lost?: true}
  end

  defp stop(state), do: end_turn(state)

  # Linked via Task.async so provider process exits take down the model Task.
  defp model_call(state, context, turn) do
    %{provider: provider, model: model} = state
    opts = [turn_id: turn] ++ state.opts
    parent = self()
    task = Task.async(fn -> run(provider, model, context, opts, parent) end)
    %{state | phase: {:calling, turn, task, false, []}}
  end

  # Catch failures as results so the provider process survives for the next turn.
  defp run(provider, model, context, opts, parent) do
    case provider.stream(model, context, opts) do
      {:ok, stream} -> consume(stream, parent)
      {:error, _} = error -> error
    end
  catch
    :exit, reason ->
      {:failed, reason}

    :throw, value ->
      {:failed, {{:nocatch, value}, __STACKTRACE__}}

    :error, error ->
      {:failed, {Exception.normalize(:error, error, __STACKTRACE__), __STACKTRACE__}}
  end

  # Bound mailbox growth so interrupts do not wait behind unbounded stream deltas.
  defp consume(stream, parent) do
    Enum.reduce_while(stream, :stream_ended, fn
      {tag, _} = terminal, _acc when tag in [:done, :error] ->
        {:halt, terminal}

      event, acc ->
        case Stream.send_checked(parent, {__MODULE__, self(), event}, :provider_behind) do
          :ok -> {:cont, acc}
          error -> {:halt, error}
        end
    end)
  end
end
