defmodule Helyx.Session.ApprovalChains do
  @moduledoc false
  # Approval chains for provider-run tool calls; tracked separately from ToolQueue.

  alias Helyx.Message.ToolCall
  alias Helyx.Session.ToolQueue

  @max_running ToolQueue.max_running()
  @max_waiting ToolQueue.max_waiting()
  @too_many "too many approval requests: #{@max_running} run and #{@max_waiting} wait"
  @second "the call has a pending approval request"

  defstruct running: %{}, waiting: []

  @type decision :: :allow | {:deny, String.t()}
  @type t :: %__MODULE__{
          running: %{String.t() => String.t()},
          waiting: [{String.t(), ToolCall.t()}]
        }
  @type effect :: {:run, String.t(), ToolCall.t()} | {:answer, String.t(), decision()}
  @type step :: {t(), [effect()]}

  @spec pending?(t(), String.t()) :: boolean()
  def pending?(%__MODULE__{} = chains, approval_id), do: approval_id in pending(chains)

  @spec request(t(), String.t(), ToolCall.t()) :: step()
  def request(%__MODULE__{} = chains, approval_id, %ToolCall{id: call_id} = call) do
    cond do
      pending_call?(chains, call_id) ->
        {chains, [{:answer, approval_id, {:deny, @second}}]}

      map_size(chains.running) < @max_running ->
        running = Map.put(chains.running, call_id, approval_id)
        {%{chains | running: running}, [{:run, approval_id, call}]}

      length(chains.waiting) < @max_waiting ->
        {%{chains | waiting: chains.waiting ++ [{approval_id, call}]}, []}

      true ->
        {chains, [{:answer, approval_id, {:deny, @too_many}}]}
    end
  end

  @spec running?(t(), String.t()) :: boolean()
  def running?(%__MODULE__{running: running}, call_id), do: is_map_key(running, call_id)

  @spec result(t(), String.t(), decision()) :: step()
  def result(%__MODULE__{} = chains, call_id, decision) do
    {approval_id, running} = Map.pop!(chains.running, call_id)
    answer = {:answer, approval_id, decision}

    case chains.waiting do
      [{next_id, call} | waiting] ->
        running = Map.put(running, call.id, next_id)
        {%{chains | running: running, waiting: waiting}, [answer, {:run, next_id, call}]}

      [] ->
        {%{chains | running: running}, [answer]}
    end
  end

  @spec pending(t()) :: [String.t()]
  def pending(%__MODULE__{} = chains),
    do: Map.values(chains.running) ++ Enum.map(chains.waiting, &elem(&1, 0))

  @spec pending_call?(t(), String.t()) :: boolean()
  def pending_call?(%__MODULE__{} = chains, call_id),
    do:
      is_map_key(chains.running, call_id) or
        Enum.any?(chains.waiting, fn {_id, call} -> call.id == call_id end)
end
