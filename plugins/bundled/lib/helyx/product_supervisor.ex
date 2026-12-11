defmodule Helyx.ProductSupervisor do
  @moduledoc """
  Server safe mode (ADR 0015 §8): runs a product's own children under an
  isolated supervisor, apart from the tree of the bare server.

  The process traps exits. When a product child fails to start, or the
  isolated supervisor dies past its restart intensity, it records the error,
  gives it to `on_error`, and goes to `:safe` mode: no product child runs,
  and the bare server and its chat stay up. `restart_full/1` starts the
  product children again after a fix or a rollback; `enter_safe_mode/1`
  stops them.

  `reload_module/2` replaces modules only when their new code compiles: it
  compiles the file to a temporary folder first, and loads the new bytecode
  only on success.

  Options of `start_link/1`:

    * `:children` - the child specs of the product (default `[]`)
    * `:safe_mode` - start with no product child running (default `false`)
    * `:on_error` - a function of one argument, called with each error
    * `:max_restarts`, `:max_seconds` - the restart intensity of the
      isolated supervisor (defaults 3 and 5)
    * `:name` - the name of the process
  """

  use GenServer

  require Logger

  @type mode :: :full | :safe
  @type status :: %{
          mode: mode(),
          running: boolean(),
          children: [term()],
          last_error: term()
        }

  @doc "Starts the product supervisor; see the module doc for the options."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "The mode, whether product children run, their ids, and the last error."
  @spec status(GenServer.server()) :: status()
  def status(server), do: GenServer.call(server, :status)

  @doc "Stops the product children and enters `:safe` mode."
  @spec enter_safe_mode(GenServer.server()) :: :ok
  def enter_safe_mode(server), do: GenServer.call(server, :enter_safe_mode)

  @doc """
  Starts the product children again. On a failure it stays in `:safe` mode
  and returns the error.
  """
  @spec restart_full(GenServer.server()) :: :ok | {:error, term()}
  def restart_full(server), do: GenServer.call(server, :restart_full)

  @doc """
  Compiles `file_path` in isolation and, only if it compiles, loads its
  modules in place of the old ones. A syntax or compile error leaves the
  loaded code as it was and returns `{:error, reason}`.
  """
  @spec reload_module(GenServer.server(), Path.t()) :: {:ok, [module()]} | {:error, term()}
  def reload_module(server, file_path),
    do: GenServer.call(server, {:reload, file_path}, :infinity)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      children: Keyword.get(opts, :children, []),
      on_error: Keyword.get(opts, :on_error),
      intensity: [
        max_restarts: Keyword.get(opts, :max_restarts, 3),
        max_seconds: Keyword.get(opts, :max_seconds, 5)
      ],
      sup: nil,
      last_error: nil
    }

    if Keyword.get(opts, :safe_mode, false) do
      {:ok, state}
    else
      {_result, state} = start_full(state)
      {:ok, state}
    end
  end

  @impl true
  def handle_call(:status, _from, state) do
    status = %{
      mode: if(state.sup, do: :full, else: :safe),
      running: state.sup != nil,
      children: child_ids(state.sup),
      last_error: state.last_error
    }

    {:reply, status, state}
  end

  def handle_call(:enter_safe_mode, _from, state), do: {:reply, :ok, stop_full(state)}

  def handle_call(:restart_full, _from, %{sup: nil} = state) do
    {result, state} = start_full(state)
    {:reply, result, state}
  end

  def handle_call(:restart_full, _from, state), do: {:reply, :ok, state}

  def handle_call({:reload, file_path}, _from, state) do
    case reload(file_path) do
      {:ok, modules} -> {:reply, {:ok, modules}, state}
      {:error, reason} -> {:reply, {:error, reason}, fail(state, {:reload, reason})}
    end
  end

  @impl true
  def handle_info({:EXIT, sup, reason}, %{sup: sup} = state) do
    {:noreply, fail(%{state | sup: nil}, {:crashed, reason})}
  end

  # Exits of other linked processes, such as a supervisor whose start failed.
  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  defp start_full(state) do
    opts = [strategy: :one_for_one] ++ state.intensity

    case Supervisor.start_link(state.children, opts) do
      {:ok, sup} ->
        {:ok, %{state | sup: sup}}

      {:error, reason} ->
        {{:error, reason}, fail(state, {:start_failed, reason})}
    end
  end

  defp stop_full(%{sup: nil} = state), do: state

  defp stop_full(%{sup: sup} = state) do
    Supervisor.stop(sup, :shutdown)

    receive do
      {:EXIT, ^sup, _reason} -> :ok
    after
      0 -> :ok
    end

    %{state | sup: nil}
  end

  defp child_ids(nil), do: []

  defp child_ids(sup),
    do: for({id, _pid, _type, _modules} <- Supervisor.which_children(sup), do: id)

  defp fail(state, error) do
    Logger.error("product supervisor: #{inspect(error)}")
    notify(state.on_error, error)
    %{state | last_error: error}
  end

  # The callback is product code too: its crash must not stop this process.
  defp notify(nil, _error), do: :ok

  defp notify(on_error, error) do
    on_error.(error)
    :ok
  catch
    kind, reason ->
      Logger.error("product supervisor: on_error failed: #{Exception.format(kind, reason)}")
  end

  defp reload(file_path) do
    with {:ok, source} <- File.read(file_path),
         {:ok, _quoted} <- Code.string_to_quoted(source, file: file_path),
         {:ok, binaries} <- compile(file_path) do
      {:ok, Enum.map(binaries, &load/1)}
    else
      {:error, {meta, message, token}} -> {:error, {:syntax, meta, message, token}}
      {:error, reason} -> {:error, reason}
    end
  end

  # `compile_to_path/3` writes the beams without loading them, so a failure
  # changes no loaded code.
  defp compile(file_path) do
    dir = Path.join(System.tmp_dir!(), "helyx-reload-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    try do
      case Kernel.ParallelCompiler.compile_to_path([file_path], dir, return_diagnostics: true) do
        {:ok, modules, _warnings} ->
          {:ok, for(module <- modules, do: {module, File.read!(beam(dir, module))})}

        {:error, errors, _warnings} ->
          {:error, {:compile, Enum.map(errors, &diagnostic/1)}}
      end
    after
      File.rm_rf!(dir)
    end
  end

  defp beam(dir, module), do: Path.join(dir, "#{module}.beam")

  defp diagnostic(%{message: message, position: position}),
    do: %{message: message, position: position}

  defp load({module, binary}) do
    :code.purge(module)
    {:module, ^module} = :code.load_binary(module, ~c"#{module}.beam", binary)
    module
  end
end
