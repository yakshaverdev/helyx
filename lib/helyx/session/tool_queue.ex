defmodule Helyx.Session.ToolQueue do
  @moduledoc false
  # Per-turn queue for Helyx-executed tool calls, enforcing concurrency and byte bounds.

  alias Helyx.Message.ToolCall
  alias Helyx.Session
  alias Helyx.Session.Turn

  @max_running 8
  @max_waiting 16
  @too_many "too many Helyx tool calls: #{@max_running} run and #{@max_waiting} wait"
  @too_large "Helyx tool calls too large: the running and waiting calls are over the byte bound"

  defstruct running: %{}, waiting: []

  @type t :: %__MODULE__{
          running: %{String.t() => {non_neg_integer(), boolean()}},
          waiting: [{ToolCall.t(), non_neg_integer(), boolean()}]
        }
  @type result_content :: String.t() | [Helyx.Message.content_block()]
  @type effect ::
          {:run, ToolCall.t()}
          | {:result, String.t(), {:ok | :error | :denied, result_content()}}
  @type step :: {t(), [effect()]}

  @doc false
  def max_running, do: @max_running

  @doc false
  def max_waiting, do: @max_waiting

  @spec request(
          t(),
          ToolCall.t(),
          non_neg_integer(),
          boolean(),
          (String.t() -> boolean()) | nil
        ) :: {:ok, step()} | :open
  def request(
        %__MODULE__{} = tools,
        %ToolCall{id: id} = call,
        bytes,
        concurrent?,
        concurrent_fn \\ nil
      ) do
    cond do
      open?(tools, id) ->
        :open

      bytes(tools) + bytes > Turn.max_message_bytes() ->
        {:ok, {tools, [{:result, id, {:error, @too_large}}]}}

      length(tools.waiting) < @max_waiting ->
        {:ok,
         start_waiting(
           %{tools | waiting: tools.waiting ++ [{call, bytes, concurrent?}]},
           [],
           concurrent_fn
         )}

      true ->
        {:ok, {tools, [{:result, id, {:error, @too_many}}]}}
    end
  end

  @spec open?(t(), String.t()) :: boolean()
  def open?(%__MODULE__{} = tools, id),
    do: is_map_key(tools.running, id) or Enum.any?(tools.waiting, &(id(&1) == id))

  @spec has_room?(t()) :: boolean()
  def has_room?(%__MODULE__{waiting: waiting}), do: length(waiting) < @max_waiting

  @spec result(
          t(),
          String.t(),
          {:ok | :error | :denied, result_content()},
          (String.t() -> boolean()) | nil
        ) ::
          step()
  def result(%__MODULE__{} = tools, id, result, concurrent_fn \\ nil) do
    {{_bytes, _concurrent?}, running} = Map.pop!(tools.running, id)
    {tools, effects} = start_waiting(%{tools | running: running}, [], concurrent_fn)
    {tools, [{:result, id, result} | effects]}
  end

  @spec park(t(), String.t(), (String.t() -> boolean()) | nil) :: step()
  def park(%__MODULE__{} = tools, id, concurrent_fn \\ nil) do
    {{_bytes, _concurrent?}, running} = Map.pop!(tools.running, id)
    start_waiting(%{tools | running: running}, [], concurrent_fn)
  end

  @spec end_turn(t()) :: [effect()]
  def end_turn(%__MODULE__{} = tools) do
    ids = Map.keys(tools.running) ++ Enum.map(tools.waiting, &id/1)
    Enum.map(ids, &{:result, &1, Session.aborted_result()})
  end

  # Head-of-line order: serial calls run alone; concurrent calls run together up to @max_running.
  # Re-evaluate `concurrent_fn` on dequeue so a tool swapped from concurrent to serial mid-turn
  # never executes concurrently under the new serial implementation.
  defp start_waiting(tools, runs, concurrent_fn) do
    case tools.waiting do
      [{call, bytes, queued_concurrent?} | waiting] ->
        concurrent? =
          if is_function(concurrent_fn, 1),
            do: concurrent_fn.(call.name),
            else: queued_concurrent?

        if may_start?(tools.running, concurrent?) do
          running = Map.put(tools.running, call.id, {bytes, concurrent?})

          start_waiting(
            %{tools | running: running, waiting: waiting},
            [{:run, call} | runs],
            concurrent_fn
          )
        else
          {tools, Enum.reverse(runs)}
        end

      [] ->
        {tools, Enum.reverse(runs)}
    end
  end

  defp may_start?(running, concurrent?),
    do:
      map_size(running) == 0 or
        (concurrent? and map_size(running) < @max_running and
           Enum.all?(running, fn {_, {_, c?}} -> c? end))

  defp id({%ToolCall{id: id}, _bytes, _concurrent?}), do: id

  defp bytes(tools),
    do:
      Enum.sum_by(Map.values(tools.running), &elem(&1, 0)) +
        Enum.sum_by(tools.waiting, &elem(&1, 1))
end
