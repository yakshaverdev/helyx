defmodule CodingAgent.Tool.DeviceCall do
  @moduledoc false
  # Shared by the Device Panel tools: calls one tool on a Device Node through
  # `CodingAgent.Node.Registry` and turns the error reasons into model text.

  alias CodingAgent.Node.Registry

  @spec invoke(String.t(), map(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def invoke(tool, %{"node_id" => node_id} = args, opts) do
    registry = Keyword.get(opts, :registry, Registry)

    case Registry.invoke(registry, node_id, tool, Map.delete(args, "node_id"), opts) do
      {:ok, text} -> {:ok, text}
      {:error, reason} -> {:error, reason(reason)}
    end
  end

  @spec reason(term()) :: String.t()
  def reason(:not_running), do: "the node registry is not running"
  def reason(:unknown_node), do: "unknown node"
  def reason(:unknown_tool), do: "the node does not advertise this tool"
  def reason(:node_disconnected), do: "the node disconnected"
  def reason(:timeout), do: "the node did not answer in time"
  def reason(reason) when is_binary(reason), do: reason
  def reason(reason), do: inspect(reason)
end
