defmodule Helyx.Provider.Codex.Approvals do
  @moduledoc false
  # Declines any approval request that does not match the active thread, turn, and open item type.

  import Helyx.Provider.Codex.Wire

  @types %{
    "item/commandExecution/requestApproval" => "commandExecution",
    "item/fileChange/requestApproval" => "fileChange"
  }

  # Encode rpc_id as JSON so integer and string JSON-RPC ids never collide.
  def dispatch(%{"id" => rpc_id, "method" => method} = request, state)
      when is_map_key(@types, method) and (is_integer(rpc_id) or is_binary(rpc_id)) do
    case {request["params"], state.phase} do
      {%{"threadId" => thread, "turnId" => turn, "itemId" => item}, {:running, _id, turn, _mode}}
      when thread == state.thread and
             :erlang.map_get(method, @types) == :erlang.map_get(item, state.items.open) ->
        approval_id = JSON.encode!(rpc_id)
        {[{:approval, approval_id, item}], put_in(state.approvals[approval_id], rpc_id)}

      _other ->
        send_line(state, %{id: rpc_id, result: %{decision: "decline"}})
        {[], state}
    end
  end

  def dispatch(%{"id" => id}, state) do
    send_line(state, %{id: id, error: %{code: -32_601, message: "not supported by Helyx"}})
    {[], state}
  end

  # A request settled before an interrupt or a close takes no later answer.
  def answer(state, approval_id, decision) do
    case Map.pop(state.approvals, approval_id) do
      {nil, _approvals} ->
        state

      {rpc_id, approvals} ->
        send_line(state, %{id: rpc_id, result: %{decision: decision(decision)}})
        %{state | approvals: approvals}
    end
  end

  def settle(state) do
    for {_id, rpc_id} <- state.approvals,
        do: send_line(state, %{id: rpc_id, result: %{decision: "cancel"}})

    %{state | approvals: %{}}
  end

  defp decision(:allow), do: "accept"
  defp decision({:deny, _reason}), do: "decline"
end
