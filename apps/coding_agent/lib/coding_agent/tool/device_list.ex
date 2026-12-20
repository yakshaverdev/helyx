defmodule CodingAgent.Tool.DeviceList do
  @moduledoc """
  The tool `device_list`: lists the connected Device Nodes (kind `:device`)
  of `CodingAgent.Node.Registry` with the tools each one advertises. Linked Helyx
  Servers are left out.
  """

  @behaviour Helyx.Tool

  alias CodingAgent.Node.Registry
  alias CodingAgent.Tool.DeviceCall
  alias Helyx.Tool.Args

  @impl true
  def name, do: "device_list"

  @impl true
  def description do
    "List the connected device nodes (simulators, emulators, phones) with their ids and tools. " <>
      "Use a node id with device_open and device_screenshot."
  end

  @impl true
  def parameters, do: %{"type" => "object", "properties" => %{}}

  @impl true
  def run(args, cwd), do: run(args, cwd, [])

  @doc "Runs the tool. Options: `:registry` (default `CodingAgent.Node.Registry`)."
  @spec run(map(), String.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def run(args, _cwd, opts) do
    registry = Keyword.get(opts, :registry, Registry)

    with {:ok, _args} <- Args.check(args, parameters()),
         pid when is_pid(pid) <- GenServer.whereis(registry) do
      {:ok, registry |> Registry.list() |> Enum.filter(&(&1.kind == :device)) |> text()}
    else
      nil -> {:error, "device_list: " <> DeviceCall.reason(:not_running)}
      {:error, text} -> {:error, "device_list: " <> text}
    end
  end

  defp text([]), do: "no connected device nodes"
  defp text(nodes), do: Enum.map_join(nodes, "\n", &node_text/1)

  defp node_text(node) do
    tools = Enum.map_join(node.tools, ", ", & &1.name)
    tools = if tools == "", do: "no tools", else: "tools: " <> tools
    "#{node.id} (#{node.name}): #{tools}"
  end
end
