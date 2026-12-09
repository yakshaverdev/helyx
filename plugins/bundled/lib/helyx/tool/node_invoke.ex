defmodule Helyx.Tool.NodeInvoke do
  @moduledoc """
  The tool `node_invoke`: lists the connected Device Nodes and Linked Helyx
  Servers, or calls one tool that a node advertises (ADR 0016 §2). The calls
  go through `Helyx.Node.Registry`.
  """

  @behaviour Helyx.Tool

  alias Helyx.Node.Registry
  alias Helyx.Tool.Args

  @impl true
  def name, do: "node_invoke"

  @impl true
  def description do
    "List the connected device nodes and linked servers with their tools (action \"list\"), " <>
      "or call one tool on one node (action \"invoke\" with node_id, tool, and arguments)."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "action" => %{"type" => "string", "enum" => ["list", "invoke"]},
        "node_id" => %{"type" => "string", "description" => "The node to call, for invoke"},
        "tool" => %{"type" => "string", "description" => "The tool of the node, for invoke"},
        "arguments" => %{"type" => "object", "description" => "The arguments of the tool"}
      },
      "required" => ["action"]
    }
  end

  @impl true
  def run(args, cwd), do: run(args, cwd, [])

  @doc """
  Runs the tool. Options: `:registry` (default `Helyx.Node.Registry`) and
  `:timeout_ms`, passed to `Helyx.Node.Registry.invoke/5`.
  """
  @spec run(map(), String.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def run(args, _cwd, opts) do
    registry = Keyword.get(opts, :registry, Registry)

    with {:ok, args} <- Args.check(args, parameters()),
         {:ok, text} <- action(args, registry, opts) do
      {:ok, text}
    else
      {:error, text} -> {:error, "node_invoke: " <> text}
    end
  end

  defp action(%{"action" => "list"}, registry, _opts) do
    case GenServer.whereis(registry) do
      nil -> {:error, reason(:not_running)}
      _pid -> {:ok, list_text(Registry.list(registry))}
    end
  end

  defp action(%{"action" => "invoke", "node_id" => id, "tool" => tool} = args, registry, opts) do
    case Registry.invoke(registry, id, tool, Map.get(args, "arguments", %{}), opts) do
      {:ok, text} -> {:ok, text}
      {:error, reason} -> {:error, reason(reason)}
    end
  end

  defp action(%{"action" => "invoke"}, _registry, _opts),
    do: {:error, "invoke needs node_id and tool"}

  defp list_text([]), do: "no connected nodes"
  defp list_text(nodes), do: Enum.map_join(nodes, "\n", &node_text/1)

  defp node_text(node) do
    tools = Enum.map_join(node.tools, "", &"\n  - #{&1.name}: #{&1.description}")
    tools = if tools == "", do: "\n  (no tools)", else: tools
    "#{node.id} (#{node.kind}, #{node.name}):" <> tools
  end

  defp reason(:not_running), do: "the node registry is not running"
  defp reason(:unknown_node), do: "unknown node"
  defp reason(:unknown_tool), do: "the node does not advertise this tool"
  defp reason(:node_disconnected), do: "the node disconnected"
  defp reason(:timeout), do: "the node did not answer in time"
  defp reason(reason) when is_binary(reason), do: reason
  defp reason(reason), do: inspect(reason)
end
