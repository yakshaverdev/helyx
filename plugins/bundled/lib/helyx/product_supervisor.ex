defmodule Helyx.ProductSupervisor do
  @moduledoc """
  Server safe mode (ADR 0015 §8): runs a product's own children under an
  isolated supervisor, apart from the tree of the bare server, and governs
  product plugin dispatch in `Helyx.Core`.

  The process traps exits. When a product child fails to start, the child
  factory raises, or the isolated supervisor dies past its restart intensity,
  it disables product plugins in Core, records the error, gives it to
  `on_error`, and goes to `:safe` mode: no product child runs, no product
  plugin dispatches (even in already-open sessions), and the bare server and
  repair chat stay up. `restart_full/1` starts the product children and
  re-enables product plugins after a fix or a rollback; `enter_safe_mode/1`
  disables product plugins and stops product children.

  `reload_module/2` compiles the file to a temporary folder first, checks
  `:code.soft_purge/1` (refusing cleanly when old code is still referenced by
  a process, never hard-purging), and loads the batch with
  `:code.atomic_load/1` so a load failure or `@on_load` callback rejects the
  whole batch without leaving partial code loaded.

  Options of `start_link/1`:

    * `:children` - the child specs of the product, or a 0-arity factory
      function returning them (default `[]`; not evaluated on a bare start)
    * `:core` - optional `Helyx.Core.name()` whose product plugins are
      disabled while in `:safe` mode
    * `:product_plugins` - product plugin modules governed by safe mode
      (default `[]`)
    * `:safe_mode` - start with no product child running and product plugins
      disabled (default `false`)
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

  @doc "Disables product plugins in Core, stops the product children, and enters `:safe` mode."
  @spec enter_safe_mode(GenServer.server()) :: :ok
  def enter_safe_mode(server), do: GenServer.call(server, :enter_safe_mode, :infinity)

  @doc """
  Starts the product children and enables product plugins again. On a failure
  it stays in `:safe` mode with product plugins disabled and returns the error.
  """
  @spec restart_full(GenServer.server()) :: :ok | {:error, term()}
  def restart_full(server), do: GenServer.call(server, :restart_full, :infinity)

  @doc """
  Compiles `file_path` in isolation, verifies no process still references old
  code with `:code.soft_purge/1`, and loads the compiled modules atomically
  with `:code.atomic_load/1`. A syntax, compile, busy-old-code, or atomic-load
  error leaves the currently loaded code untouched and returns `{:error, reason}`.
  """
  @spec reload_module(GenServer.server(), Path.t()) :: {:ok, [module()]} | {:error, term()}
  def reload_module(server, file_path),
    do: GenServer.call(server, {:reload, file_path}, :infinity)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      children: Keyword.get(opts, :children, []),
      core: Keyword.get(opts, :core),
      product_plugins: Keyword.get(opts, :product_plugins, []),
      on_error: Keyword.get(opts, :on_error),
      intensity: [
        max_restarts: Keyword.get(opts, :max_restarts, 3),
        max_seconds: Keyword.get(opts, :max_seconds, 5)
      ],
      sup: nil,
      last_error: nil
    }

    if Keyword.get(opts, :safe_mode, false) do
      disable_product_plugins(state)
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

  def handle_call(:enter_safe_mode, _from, state) do
    disable_product_plugins(state)
    {:reply, :ok, stop_full(state)}
  end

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
    disable_product_plugins(state)
    {:noreply, fail(%{state | sup: nil}, {:crashed, reason})}
  end

  # Exits of other linked processes, such as a supervisor whose start failed.
  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  defp start_full(state) do
    opts = [strategy: :one_for_one] ++ state.intensity

    with {:ok, specs} <- resolve_children(state.children),
         {:ok, sup} <- start_sup(specs, opts) do
      case enable_product_plugins(state) do
        :ok ->
          {:ok, %{state | sup: sup}}

        {:error, reason} ->
          stop_sup(sup)
          disable_product_plugins(state)
          {{:error, reason}, fail(state, {:start_failed, reason})}
      end
    else
      {:error, reason} ->
        disable_product_plugins(state)
        {{:error, reason}, fail(state, {:start_failed, reason})}
    end
  end

  defp start_sup(specs, opts) do
    Supervisor.start_link(specs, opts)
  rescue
    exception -> {:error, {:exception, exception}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp resolve_children(children) when is_list(children) do
    if List.improper?(children),
      do: {:error, {:invalid_children, children}},
      else: {:ok, children}
  end

  defp resolve_children(factory) when is_function(factory, 0) do
    case factory.() do
      children when is_list(children) ->
        resolve_children(children)

      other ->
        {:error, {:invalid_children, other}}
    end
  rescue
    exception -> {:error, {:children_failed, {:exception, exception}}}
  catch
    kind, reason -> {:error, {:children_failed, {kind, reason}}}
  end

  defp resolve_children(other), do: {:error, {:invalid_children, other}}

  defp stop_full(%{sup: nil} = state), do: state

  defp stop_full(%{sup: sup} = state) do
    stop_sup(sup)
    %{state | sup: nil}
  end

  defp stop_sup(sup) do
    Supervisor.stop(sup, :shutdown)

    receive do
      {:EXIT, ^sup, _reason} -> :ok
    after
      0 -> :ok
    end
  end

  defp disable_product_plugins(%{core: nil}), do: :ok
  defp disable_product_plugins(%{product_plugins: []}), do: :ok

  defp disable_product_plugins(%{core: core, product_plugins: plugins}) do
    Helyx.Core.disable_plugins(core, plugins)
  rescue
    ArgumentError -> :ok
  end

  defp enable_product_plugins(%{core: nil}), do: :ok
  defp enable_product_plugins(%{product_plugins: []}), do: :ok

  defp enable_product_plugins(%{core: core, product_plugins: plugins}) do
    Helyx.Core.enable_plugins(core, plugins)
  rescue
    ArgumentError -> {:error, :core_not_running}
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

  @compile_script """
  [file_path, dir, paths_file, result_file] = System.argv()
  paths = paths_file |> File.read!() |> :erlang.binary_to_term()
  :code.add_pathsz(paths)

  result =
    case Kernel.ParallelCompiler.compile_to_path([file_path], dir, return_diagnostics: true) do
      {:ok, modules, _warnings} ->
        {:ok, modules}

      {:error, errors, _warnings} ->
        {:error,
         Enum.map(errors, fn %{message: message, position: position} ->
           %{message: message, position: position}
         end)}
    end

  File.write!(result_file, :erlang.term_to_binary(result))
  """

  defp reload(file_path) do
    with {:ok, source} <- File.read(file_path),
         {:ok, quoted} <- Code.string_to_quoted(source, file: file_path),
         {:ok, binaries} <- compile(file_path, quoted),
         {:ok, modules} <- load(binaries) do
      {:ok, modules}
    else
      {:error, {meta, message, token}} -> {:error, {:syntax, meta, message, token}}
      {:error, reason} -> {:error, reason}
    end
  end

  # Compile in a separate Elixir OS process when `elixir` is available so
  # compile-time code (including `@compile @opts` autoloads and macros) cannot
  # mutate the running VM ahead of `soft_purge/1` + `atomic_load/1`.
  defp compile(file_path, quoted) do
    dir = Path.join(System.tmp_dir!(), "helyx-reload-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    try do
      case System.find_executable("elixir") do
        nil -> compile_in_vm(file_path, quoted, dir)
        elixir -> compile_isolated(elixir, file_path, dir)
      end
    after
      File.rm_rf!(dir)
    end
  end

  defp compile_isolated(elixir, file_path, dir) do
    paths_file = Path.join(dir, ".paths.bin")
    result_file = Path.join(dir, ".result.bin")
    File.write!(paths_file, :erlang.term_to_binary(:code.get_path()))

    case System.cmd(
           elixir,
           ["-e", @compile_script, "--", file_path, dir, paths_file, result_file],
           stderr_to_stdout: true
         ) do
      {_output, 0} ->
        read_isolated_result(result_file, dir)

      {output, status} ->
        {:error, {:compile_process_failed, status, String.trim(output)}}
    end
  end

  defp read_isolated_result(result_file, dir) do
    case File.read(result_file) do
      {:ok, binary} ->
        case :erlang.binary_to_term(binary) do
          {:ok, modules} ->
            {:ok, for(module <- modules, do: {module, File.read!(beam(dir, module))})}

          {:error, diagnostics} ->
            {:error, {:compile, diagnostics}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp compile_in_vm(file_path, quoted, dir) do
    with :ok <- check_no_autoload(quoted) do
      case Kernel.ParallelCompiler.compile_to_path([file_path], dir, return_diagnostics: true) do
        {:ok, modules, _warnings} ->
          {:ok, for(module <- modules, do: {module, File.read!(beam(dir, module))})}

        {:error, errors, _warnings} ->
          {:error, {:compile, Enum.map(errors, &diagnostic/1)}}
      end
    end
  end

  defp check_no_autoload(quoted) do
    {_, found?} =
      Macro.prewalk(quoted, false, fn
        {:@, _meta, [{:compile, _cmeta, args}]} = node, acc ->
          {node, acc or autoload_opt?(args)}

        node, acc ->
          {node, acc}
      end)

    if found?, do: {:error, {:compile_option_not_allowed, :autoload}}, else: :ok
  end

  defp autoload_opt?(args) when is_list(args), do: Enum.any?(args, &autoload_arg?/1)
  defp autoload_opt?(_other), do: false

  defp autoload_arg?({:autoload, false}), do: false
  defp autoload_arg?({:autoload, _val}), do: true
  defp autoload_arg?({:{}, _meta, [:autoload, false]}), do: false
  defp autoload_arg?({:{}, _meta, [:autoload, _val]}), do: true
  defp autoload_arg?(list) when is_list(list), do: Enum.any?(list, &autoload_arg?/1)
  defp autoload_arg?(_other), do: false

  defp beam(dir, module), do: Path.join(dir, "#{module}.beam")

  defp diagnostic(%{message: message, position: position}),
    do: %{message: message, position: position}

  defp load([]), do: {:ok, []}

  defp load(binaries) do
    modules = Enum.map(binaries, &elem(&1, 0))
    items = for {module, binary} <- binaries, do: {module, ~c"#{module}.beam", binary}

    with :ok <- soft_purge(modules),
         :ok <- atomic_load(items) do
      {:ok, modules}
    end
  end

  defp soft_purge(modules) do
    case Enum.reject(modules, &:code.soft_purge/1) do
      [] -> :ok
      busy -> {:error, {:old_code_in_use, busy}}
    end
  end

  defp atomic_load(items) do
    case :code.atomic_load(items) do
      :ok -> :ok
      {:error, reasons} -> {:error, {:load, reasons}}
    end
  end
end
