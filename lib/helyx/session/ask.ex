defmodule Helyx.Session.Ask do
  @moduledoc false

  @max_request_bytes 65_536

  def max_request_bytes, do: @max_request_bytes

  @spec check_request(term()) :: :ok | {:error, :invalid_request}
  def check_request(request) do
    cond do
      Helyx.Session.Input.json_object(request, @max_request_bytes) != :ok ->
        {:error, :invalid_request}

      is_map_key(request, "kind") and not Helyx.UIBlock.envelope?(request) ->
        {:error, :invalid_request}

      true ->
        :ok
    end
  end

  def ask(kind, request) do
    ctx = Helyx.Tool.context()
    %{core: core, session_id: id, call_id: call_id, tool: tool} = ctx

    if Helyx.Session.Input.json_object(request, @max_request_bytes) != :ok,
      do: raise(ArgumentError, "an ask request is a JSON object of at most 64 KiB")

    if is_map_key(request, "kind") and not Helyx.UIBlock.envelope?(request),
      do: raise(ArgumentError, "an ask request with a kind is a UI block")

    msg =
      case Map.get(ctx, :parent_call_id) do
        nil -> {:ask, kind, call_id, tool, request}
        parent_call_id -> {:ask, kind, call_id, parent_call_id, tool, request}
      end

    GenServer.call(Helyx.Session.Server.via(core, id), msg, :infinity)
  end
end
