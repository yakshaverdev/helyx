defmodule CodingAgent.Node.Registry do
  @moduledoc """
  Tracks the connected Device Nodes and Linked Helyx Servers (ADR 0016 §2).

  A connection process registers its node with the tools the node advertises.
  The registry monitors that process and removes the node when it exits.
  `invoke/5` sends a tool call to the connection process and waits for the
  result in the calling process, so a slow node never blocks the registry.

  The connection process receives `{:helyx_node_invoke, ref, from, tool, args}`
  and replies with `send(from, {:helyx_node_result, ref, {:ok, text} | {:error, reason}})`.
  """

  use GenServer

  @id_pattern ~r/\A[A-Za-z0-9._-]{1,64}\z/
  @default_timeout_ms 30_000

  @type kind :: :device | :server
  @type tool :: %{name: String.t(), description: String.t(), parameters: map()}
  @type info :: %{name: String.t(), kind: kind(), tools: [tool()]}
  @type entry :: %{
          id: String.t(),
          name: String.t(),
          kind: kind(),
          tools: [tool()],
          connected_at: DateTime.t()
        }

  @doc "Starts a registry. `:name` defaults to `#{inspect(__MODULE__)}`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Registers `node_id` with `info`, served by `handler_pid`.

  A second registration of the same id replaces the first one.
  """
  @spec register(GenServer.server(), String.t(), map(), pid()) :: :ok | {:error, atom()}
  def register(registry \\ __MODULE__, node_id, info, handler_pid \\ self()) do
    with :ok <- check_id(node_id),
         {:ok, info} <- check_info(info) do
      GenServer.call(registry, {:register, node_id, info, handler_pid})
    end
  end

  @doc "Removes `node_id`. Removing an unknown id is a no-op."
  @spec unregister(GenServer.server(), String.t()) :: :ok
  def unregister(registry \\ __MODULE__, node_id),
    do: GenServer.call(registry, {:unregister, node_id})

  @doc "Lists the connected nodes, sorted by id."
  @spec list(GenServer.server()) :: [entry()]
  def list(registry \\ __MODULE__), do: GenServer.call(registry, :list)

  @doc "Fetches one connected node."
  @spec fetch(GenServer.server(), String.t()) :: {:ok, entry()} | :error
  def fetch(registry \\ __MODULE__, node_id), do: GenServer.call(registry, {:fetch, node_id})

  @doc """
  Calls `tool_name` with `args` on `node_id` and waits for the result.

  Options: `:timeout_ms` (default #{@default_timeout_ms}).
  """
  @spec invoke(GenServer.server(), String.t(), String.t(), map(), keyword()) ::
          {:ok, String.t()}
          | {:error,
             :not_running | :unknown_node | :unknown_tool | :node_disconnected | :timeout | term()}
  def invoke(registry \\ __MODULE__, node_id, tool_name, args, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    with {:ok, handler} <- handler(registry, node_id, tool_name) do
      await(handler, tool_name, args, timeout)
    end
  end

  defp handler(registry, node_id, tool_name) do
    case GenServer.whereis(registry) do
      nil -> {:error, :not_running}
      pid -> GenServer.call(pid, {:handler, node_id, tool_name})
    end
  catch
    :exit, {:noproc, _} -> {:error, :not_running}
  end

  defp await(handler, tool_name, args, timeout) do
    monitor = Process.monitor(handler)
    ref = make_ref()
    send(handler, {:helyx_node_invoke, ref, self(), tool_name, args})

    receive do
      {:helyx_node_result, ^ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        {:error, :node_disconnected}
    after
      timeout ->
        Process.demonitor(monitor, [:flush])
        {:error, :timeout}
    end
  end

  defp check_id(id) when is_binary(id) do
    if Regex.match?(@id_pattern, id), do: :ok, else: {:error, :invalid_node_id}
  end

  defp check_id(_id), do: {:error, :invalid_node_id}

  defp check_info(%{name: name, kind: kind, tools: tools})
       when is_binary(name) and kind in [:device, :server] and is_list(tools) do
    if Enum.all?(tools, &tool?/1),
      do:
        {:ok,
         %{
           name: name,
           kind: kind,
           tools: Enum.map(tools, &Map.take(&1, [:name, :description, :parameters]))
         }},
      else: {:error, :invalid_tools}
  end

  defp check_info(_info), do: {:error, :invalid_info}

  defp tool?(%{name: name, description: description, parameters: parameters}),
    do: is_binary(name) and is_binary(description) and is_map(parameters)

  defp tool?(_tool), do: false

  @impl true
  def init(:ok), do: {:ok, %{nodes: %{}, monitors: %{}}}

  @impl true
  def handle_call({:register, id, info, pid}, _from, state) do
    state = drop(state, id)
    monitor = Process.monitor(pid)

    node =
      Map.merge(info, %{id: id, connected_at: DateTime.utc_now(), pid: pid, monitor: monitor})

    {:reply, :ok,
     %{
       state
       | nodes: Map.put(state.nodes, id, node),
         monitors: Map.put(state.monitors, monitor, id)
     }}
  end

  def handle_call({:unregister, id}, _from, state), do: {:reply, :ok, drop(state, id)}

  def handle_call(:list, _from, state) do
    entries = state.nodes |> Map.values() |> Enum.sort_by(& &1.id) |> Enum.map(&entry/1)
    {:reply, entries, state}
  end

  def handle_call({:fetch, id}, _from, state) do
    reply = with {:ok, node} <- Map.fetch(state.nodes, id), do: {:ok, entry(node)}
    {:reply, reply, state}
  end

  def handle_call({:handler, id, tool_name}, _from, state) do
    reply =
      case Map.fetch(state.nodes, id) do
        :error ->
          {:error, :unknown_node}

        {:ok, node} ->
          if Enum.any?(node.tools, &(&1.name == tool_name)),
            do: {:ok, node.pid},
            else: {:error, :unknown_tool}
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, monitor) do
      {nil, _monitors} ->
        {:noreply, state}

      {id, monitors} ->
        {:noreply, %{state | nodes: Map.delete(state.nodes, id), monitors: monitors}}
    end
  end

  defp drop(state, id) do
    case Map.pop(state.nodes, id) do
      {nil, _nodes} ->
        state

      {node, nodes} ->
        Process.demonitor(node.monitor, [:flush])
        %{state | nodes: nodes, monitors: Map.delete(state.monitors, node.monitor)}
    end
  end

  defp entry(node), do: Map.take(node, [:id, :name, :kind, :tools, :connected_at])
end
