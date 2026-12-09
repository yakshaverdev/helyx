defmodule Helyx.Session.Ask do
  @moduledoc false

  @max_request_bytes 65_536

  def max_request_bytes, do: @max_request_bytes

  # Block plugin code until the session registers this Task so asks cannot race ahead.
  def await_go do
    receive do
      :helyx_go -> :ok
    end
  end

  def asker({:call, call_id}), do: {:tool, call_id}
  def asker({:hook, chain_id, _run}), do: {:hook, chain_id}
  def asker(_kind), do: nil

  def ask(kind, request) do
    %{core: core, session_id: id, call_id: call_id, tool: tool} = Helyx.Tool.context()

    if Helyx.Session.Input.json_object(request, @max_request_bytes) != :ok,
      do: raise(ArgumentError, "an ask request is a JSON object of at most 64 KiB")

    if is_map_key(request, "kind") and not Helyx.UIBlock.envelope?(request),
      do: raise(ArgumentError, "an ask request with a kind is a UI block")

    GenServer.call(
      Helyx.Session.Server.via(core, id),
      {:ask, kind, call_id, tool, request},
      :infinity
    )
  end
end
