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
  chat stay up. `restart_full/1` starts the product children and re-enables
  product plugins after a fix or a rollback; `enter_safe_mode/1` disables
  product plugins and stops product children.

  `reload_module/2` compiles a trusted local source file to a temporary
  folder first (module bodies execute during compilation, while
  `CompileGuard` blocks `@compile :autoload`), refuses to purge or load
  modules under the bare-layer `Helyx` namespace (or outside `:namespace`
  when configured), checks `:code.soft_purge/1` (refusing cleanly when old
  code is still referenced by a process, never hard-purging), and loads the
  batch with `:code.atomic_load/1` so a load failure or `@on_load` callback
  rejects the whole batch without leaving partial code loaded.

  Options of `start_link/1`:

    * `:children` - the child specs of the product, or a 0-arity factory
      function returning them (default `[]`; not evaluated on a bare start)
    * `:core` - optional `Helyx.Core.name()` whose product plugins are
      disabled while in `:safe` mode
    * `:product_plugins` - product plugin modules governed by safe mode
      (default `[]`)
    * `:namespace` - optional module prefix (atom or string, e.g. `MyProduct`)
      restricting `reload_module/2` to modules equal to or under that prefix
      (bare-layer `Helyx.*` modules are always refused)
    * `:compile_timeout_ms` - maximum milliseconds allowed for a
      `reload_module/2` compilation before it is aborted (default `30_000`)
    * `:safe_mode` - start with no product child running and product plugins
      disabled (default `false`)
    * `:safe_mode_reason` - optional sanitized reason string recorded in
      `last_error` when booting in `:safe` mode (for example when `:state_file`
      is disabled or unwritable)
    * `:state_file` - optional path (e.g. `<root>/.helyx/safe_mode`) used to
      persist safe mode across restarts; if present at init the supervisor
      boots in `:safe` mode with the recorded reason in `last_error`, and the
      file is removed when `restart_full/1` succeeds
    * `:on_error` - a function of one argument, called with each error
    * `:max_restarts`, `:max_seconds` - the restart intensity of the
      isolated supervisor (defaults 3 and 5)
    * `:name` - the name of the process
  """

  use GenServer

  require Logger

  alias Helyx.ProductSupervisor.CompileGuard

  @default_compile_timeout_ms 30_000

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
  @spec status(GenServer.server(), timeout()) :: status()
  def status(server, timeout \\ 5_000), do: GenServer.call(server, :status, timeout)

  @doc """
  Disables product plugins in Core, stops the product children, and enters
  `:safe` mode. Returns `{:error, {:state_file, reason}}` if safe mode was
  entered in memory but persisting `:state_file` failed.
  """
  @spec enter_safe_mode(GenServer.server()) :: :ok | {:error, term()}
  def enter_safe_mode(server), do: GenServer.call(server, :enter_safe_mode, :infinity)

  @doc """
  Starts the product children and enables product plugins again. On a failure
  it stays in `:safe` mode with product plugins disabled and returns the error.
  """
  @spec restart_full(GenServer.server()) :: :ok | {:error, term()}
  def restart_full(server), do: GenServer.call(server, :restart_full, :infinity)

  @doc """
  Compiles trusted local source `file_path` in-VM (so module bodies run during
  compilation), while `CompileGuard` blocks `@compile :autoload` and `load/2`
  refuses to purge or load any bare-layer `Helyx.*` module or module outside
  `:namespace`. Before loading, verifies no process still references old code
  with `:code.soft_purge/1` and loads the compiled modules atomically with
  `:code.atomic_load/1`. A syntax, compile, namespace, busy-old-code, or
  atomic-load error leaves the currently loaded code untouched and returns
  `{:error, reason}`.
  """
  @spec reload_module(GenServer.server(), Path.t()) :: {:ok, [module()]} | {:error, term()}
  def reload_module(server, file_path),
    do: GenServer.call(server, {:reload, file_path}, :infinity)

  @doc """
  Validates a candidate plugin list against `Helyx.Core`'s plugin rules
  without starting Core, catching exceptions or exits from plugin callbacks.
  """
  @spec validate_plugins([module()], %{atom() => term()}) :: :ok | {:error, term()}
  def validate_plugins(plugins, plugin_config \\ %{}) do
    with {:ok, table} <- Helyx.Core.Plugins.resolve(plugins),
         {:ok, providers} <- check_providers(table),
         {:ok, _ids, _by_mod} <- Helyx.Core.Plugins.provider_ids(providers, plugin_config),
         {:ok, _limited} <- Helyx.Core.Plugins.limit_providers(providers),
         {:ok, _hooks} <- Helyx.Core.Plugins.hooks(Map.get(table, Helyx.Hook, []), plugin_config),
         tools = Map.get(table, Helyx.Tool, []),
         :ok <- Helyx.Core.Plugins.tools(tools) do
      check_tool_specs(tools)
    end
  rescue
    exception -> {:error, {:plugin_callback_failed, exception}}
  catch
    kind, reason -> {:error, {:plugin_callback_failed, {kind, reason}}}
  end

  @doc """
  Atomically writes the durable safe-mode marker JSON file at `path`.
  """
  @spec record_safe_mode(Path.t() | nil, term()) :: :ok | {:error, term()}
  def record_safe_mode(nil, _reason), do: :ok

  def record_safe_mode(path, reason) when is_binary(path) do
    path = Path.expand(path)
    tmp = "#{path}.tmp-#{System.unique_integer([:positive])}"

    payload =
      JSON.encode!(%{
        "mode" => "safe",
        "reason" => format_reason(reason),
        "entered_at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      })

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, payload),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, err} ->
        _ = File.rm(tmp)
        Logger.error("product supervisor: failed to write safe mode marker: #{inspect(err)}")
        {:error, err}
    end
  end

  @doc "Sanitized one-line summary of a supervisor or plugin error."
  @spec format_error(term()) :: String.t()
  def format_error(error), do: error_summary(error)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state_file =
      case Keyword.get(opts, :state_file) do
        path when is_binary(path) and path != "" -> Path.expand(path)
        _other -> nil
      end

    state = %{
      children: Keyword.get(opts, :children, []),
      core: Keyword.get(opts, :core),
      product_plugins: Keyword.get(opts, :product_plugins, []),
      namespace: normalize_namespace(Keyword.get(opts, :namespace)),
      compile_timeout_ms: Keyword.get(opts, :compile_timeout_ms, @default_compile_timeout_ms),
      state_file: state_file,
      on_error: Keyword.get(opts, :on_error),
      intensity: [
        max_restarts: Keyword.get(opts, :max_restarts, 3),
        max_seconds: Keyword.get(opts, :max_seconds, 5)
      ],
      sup: nil,
      child_monitors: %{},
      last_child_exit: nil,
      last_error: nil
    }

    marker_exists? = state_file != nil and File.exists?(state_file)

    if Keyword.get(opts, :safe_mode, false) == true or marker_exists? do
      disable_product_plugins(state)

      last_error =
        boot_last_error(Keyword.get(opts, :safe_mode_reason), marker_exists?, state_file)

      {:ok, %{state | last_error: last_error}}
    else
      {_result, state} = start_full(state)
      {:ok, state}
    end
  end

  defp boot_last_error(reason, _marker_exists?, _state_file)
       when is_binary(reason) and reason != "",
       do: reason

  defp boot_last_error(_reason, true, state_file), do: read_safe_mode_reason(state_file)
  defp boot_last_error(_reason, false, _state_file), do: nil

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

    {last_error, marker_reason} =
      if state.sup == nil and state.last_error != nil do
        {state.last_error, state.last_error}
      else
        {"manual", "manual"}
      end

    state = %{stop_full(state) | last_error: last_error}

    case record_safe_mode(state.state_file, marker_reason) do
      :ok -> {:reply, :ok, state}
      {:error, reason} -> {:reply, {:error, {:state_file, reason}}, state}
    end
  end

  def handle_call(:restart_full, _from, %{sup: nil} = state) do
    {result, state} = start_full(state)
    {:reply, result, state}
  end

  def handle_call(:restart_full, _from, state) do
    {result, state} = clear_marker_for_full(state)
    {:reply, result, state}
  end

  def handle_call({:reload, file_path}, _from, state) do
    case reload(file_path, state.compile_timeout_ms, state.namespace) do
      {:ok, modules} -> {:reply, {:ok, modules}, clear_reload_error(state)}
      {:error, reason} -> {:reply, {:error, reason}, fail(state, {:reload, reason})}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.child_monitors, ref) do
      {nil, _monitors} ->
        {:noreply, state}

      {{id, _child_pid}, monitors} ->
        last_exit =
          if reason in [:normal, :shutdown, :killed, :noproc],
            do: state.last_child_exit,
            else: {id, reason}

        monitors = if state.sup, do: refresh_child_monitors(state.sup, monitors), else: monitors
        {:noreply, %{state | child_monitors: monitors, last_child_exit: last_exit}}
    end
  end

  def handle_info({:EXIT, sup, reason}, %{sup: sup} = state) do
    error = crash_error(reason, state.last_child_exit)
    demonitor_children(state.child_monitors)
    disable_product_plugins(state)
    record_safe_mode(state.state_file, error_summary(error))

    {:noreply, fail(%{state | sup: nil, child_monitors: %{}, last_child_exit: nil}, error)}
  end

  # Exits of other linked processes, such as a supervisor whose start failed.
  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  # Late tracer report arriving after compile cleanup.
  def handle_info({:compile_worker, _pid}, state), do: {:noreply, state}

  defp start_full(state) do
    opts = [strategy: :one_for_one] ++ state.intensity

    with {:ok, specs} <- resolve_children(state.children),
         {:ok, sup} <- start_sup(specs, opts) do
      case enable_product_plugins(state) do
        :ok ->
          monitors = monitor_children(sup)

          clear_marker_for_full(%{
            state
            | sup: sup,
              child_monitors: monitors,
              last_child_exit: nil
          })

        {:error, reason} ->
          stop_sup(sup)
          fail_start(state, reason)
      end
    else
      {:error, reason} -> fail_start(state, reason)
    end
  end

  defp clear_marker_for_full(state) do
    case clear_safe_mode(state.state_file) do
      :ok ->
        {:ok, %{state | last_error: nil}}

      {:error, reason} ->
        error = {:state_file, reason}
        {{:error, error}, %{state | last_error: error}}
    end
  end

  defp fail_start(state, reason) do
    disable_product_plugins(state)
    error = {:start_failed, reason}
    record_safe_mode(state.state_file, error_summary(error))
    {{:error, reason}, fail(state, error)}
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
      do: {:error, :invalid_children},
      else: {:ok, children}
  end

  defp resolve_children(factory) when is_function(factory, 0) do
    case factory.() do
      children when is_list(children) ->
        resolve_children(children)

      _other ->
        {:error, :invalid_children}
    end
  rescue
    exception -> {:error, {:children_failed, {:exception, exception}}}
  catch
    kind, reason -> {:error, {:children_failed, {kind, reason}}}
  end

  defp resolve_children(_other), do: {:error, :invalid_children}

  defp stop_full(%{sup: nil} = state), do: state

  defp stop_full(%{sup: sup} = state) do
    demonitor_children(state.child_monitors)
    stop_sup(sup)
    %{state | sup: nil, child_monitors: %{}, last_child_exit: nil}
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
    with :ok <- Helyx.Core.enable_plugins(core, plugins),
         {:ok, _specs} <- safe_tool_specs(core) do
      :ok
    end
  rescue
    ArgumentError -> {:error, :core_not_running}
  end

  defp safe_tool_specs(core) do
    Helyx.Tool.specs(core)
  rescue
    exception -> {:error, {:plugin_callback_failed, exception}}
  catch
    kind, reason -> {:error, {:plugin_callback_failed, {kind, reason}}}
  end

  defp check_tool_specs(tools) do
    fixed = Enum.reject(tools, &Helyx.Tool.source?/1)

    with {:ok, names} <- collect_tool_names(fixed) do
      case names -- Enum.uniq(names) do
        [] -> :ok
        [dup | _] -> {:error, {:duplicate_tool_name, dup}}
      end
    end
  end

  defp collect_tool_names(tools) do
    Enum.reduce_while(tools, {:ok, []}, fn tool, {:ok, acc} ->
      name = tool.name()

      if is_binary(name) and name != "" and
           Helyx.Session.ToolSpecs.spec_error(tool.description(), tool.parameters()) == nil do
        {:cont, {:ok, [name | acc]}}
      else
        {:halt, {:error, {:bad_tool_spec, inspect(tool)}}}
      end
    end)
  end

  defp child_ids(nil), do: []

  defp child_ids(sup) do
    for {id, _pid, _type, _modules} <- safe_which_children(sup), do: id
  end

  defp monitor_children(sup), do: refresh_child_monitors(sup, %{})

  defp refresh_child_monitors(sup, existing) do
    monitored_pids = MapSet.new(existing, fn {_ref, {_id, pid}} -> pid end)

    Enum.reduce(safe_which_children(sup), existing, fn
      {id, pid, _type, _modules}, acc when is_pid(pid) ->
        if MapSet.member?(monitored_pids, pid),
          do: acc,
          else: Map.put(acc, Process.monitor(pid), {id, pid})

      _other, acc ->
        acc
    end)
  end

  defp demonitor_children(monitors) do
    Enum.each(monitors, fn {ref, _entry} -> Process.demonitor(ref, [:flush]) end)
  end

  defp clear_reload_error(%{last_error: {:reload, _}} = state), do: %{state | last_error: nil}
  defp clear_reload_error(state), do: state

  defp safe_which_children(sup) do
    Supervisor.which_children(sup)
  catch
    :exit, _reason -> []
  end

  defp crash_error(:shutdown, {id, reason}) when reason != :killed,
    do: {:crashed, {:child, id, reason}}

  defp crash_error(reason, _last_child_exit), do: {:crashed, reason}

  defp fail(state, error) do
    Logger.error("product supervisor: #{error_summary(error)}")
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
      Logger.error("product supervisor: on_error failed (#{kind}: #{reason_summary(reason)})")
  end

  defp error_summary({:product_plugin_child_spec, _mod} = error), do: reason_summary(error)
  defp error_summary({tag, inner}) when is_atom(tag), do: "#{tag}: #{reason_summary(inner)}"
  defp error_summary(other), do: reason_summary(other)

  defp check_providers(%{Helyx.Provider => providers}), do: {:ok, providers}
  defp check_providers(_table), do: {:error, {:missing_plugin, Helyx.Provider}}

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: error_summary(reason)

  defp read_safe_mode_reason(path) do
    with {:ok, content} <- File.read(path),
         {:ok, %{"reason" => reason}} when is_binary(reason) and reason != "" <-
           JSON.decode(content) do
      reason
    else
      _other -> nil
    end
  end

  defp clear_safe_mode(nil), do: :ok

  defp clear_safe_mode(path) do
    case File.rm(path) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.error("product supervisor: failed to remove safe mode marker: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp reason_summary({:shutdown, {:failed_to_start_child, id, reason}}) do
    "failed_to_start_child(#{id_summary(id)}): #{reason_summary(reason)}"
  end

  defp reason_summary({:child, id, reason}) do
    "child(#{id_summary(id)}): #{reason_summary(reason)}"
  end

  defp reason_summary({:product_plugin_child_spec, mod}) when is_atom(mod) do
    "product plugin #{inspect(mod)} exports child_spec/1; move product processes to Plugin.children/0"
  end

  defp reason_summary({%mod{}, stack}) when is_list(stack) do
    inspect(mod) <> format_top_frame(stack)
  end

  defp reason_summary({reason, stack}) when is_list(stack) do
    case format_top_frame(stack) do
      "" -> reason_summary(reason)
      frame -> reason_summary(reason) <> frame
    end
  end

  defp reason_summary(%mod{}), do: inspect(mod)
  defp reason_summary(atom) when is_atom(atom), do: inspect(atom)
  defp reason_summary({tag, inner}) when is_atom(tag), do: "#{tag}: #{reason_summary(inner)}"

  defp reason_summary(tuple) when is_tuple(tuple) and tuple_size(tuple) > 0,
    do: reason_summary(elem(tuple, 0))

  defp reason_summary(_other), do: "term"

  defp format_top_frame(stack) do
    case Enum.find(stack, &frame_with_location?/1) || Enum.find(stack, &stack_frame?/1) do
      {m, f, a, loc} ->
        arity = if is_list(a), do: length(a), else: a
        " at #{Exception.format_mfa(m, f, arity)}#{format_location(loc)}"

      nil ->
        ""
    end
  end

  defp frame_with_location?({m, f, a, loc})
       when is_atom(m) and is_atom(f) and (is_integer(a) or is_list(a)) and is_list(loc),
       do: Keyword.has_key?(loc, :file) and Keyword.has_key?(loc, :line)

  defp frame_with_location?(_other), do: false

  defp stack_frame?({m, f, a, _loc})
       when is_atom(m) and is_atom(f) and (is_integer(a) or is_list(a)),
       do: true

  defp stack_frame?(_other), do: false

  defp format_location(loc) when is_list(loc) do
    case {Keyword.get(loc, :file), Keyword.get(loc, :line)} do
      {file, line} when (is_list(file) or is_binary(file)) and is_integer(line) ->
        " (#{Path.basename(to_string(file))}:#{line})"

      _other ->
        ""
    end
  end

  defp format_location(_loc), do: ""

  defp id_summary(id) when is_atom(id), do: inspect(id)
  defp id_summary(_id), do: "child"

  defp reload(file_path, timeout_ms, namespace) do
    abs_path = Path.expand(file_path)

    with {:ok, source} <- File.read(abs_path),
         {:ok, _quoted} <- Code.string_to_quoted(source, file: abs_path),
         {:ok, binaries} <- compile(abs_path, timeout_ms),
         {:ok, modules} <- load(binaries, namespace) do
      {:ok, modules}
    else
      {:error, {meta, message, token}} -> {:error, {:syntax, meta, message, token}}
      {:error, reason} -> {:error, reason}
    end
  end

  # Compile in-VM to a temporary folder so reloaded modules see the running
  # VM's code, `Application.compile_env/3`, and `Mix.env()`, while
  # `CompileGuard` blocks any `@compile` autoload option (including computed
  # attributes and `@before_compile` callbacks) ahead of `soft_purge/1` +
  # `atomic_load/1` and a monitored worker enforces `timeout_ms`.
  defp compile(abs_path, timeout_ms) do
    dir =
      Path.expand(
        Path.join(System.tmp_dir!(), "helyx-reload-#{System.unique_integer([:positive])}")
      )

    File.mkdir_p!(dir)

    try do
      :global.trans({{__MODULE__, :compile}, self()}, fn ->
        compile_guarded(abs_path, dir, timeout_ms)
      end)
    after
      File.rm_rf!(dir)
    end
  end

  defp compile_guarded(abs_path, dir, timeout_ms) do
    loaded_before = MapSet.new(:code.all_loaded(), &elem(&1, 0))
    prev_tracers = Code.get_compiler_option(:tracers)
    CompileGuard.set_target(abs_path, self())
    Code.put_compiler_option(:tracers, [CompileGuard | prev_tracers])

    try do
      run_compile_worker(abs_path, dir, timeout_ms)
    after
      Code.put_compiler_option(:tracers, prev_tracers)
      CompileGuard.clear_target()
      drain_worker_messages([])
      cleanup_compiled_dir(dir, loaded_before)
    end
  end

  defp cleanup_compiled_dir(dir, loaded_before) do
    expanded_dir = Path.expand(dir)
    _ = :code.del_path(String.to_charlist(expanded_dir))
    prefix = expanded_dir <> "/"

    for {mod, file} <- :code.all_loaded(),
        not MapSet.member?(loaded_before, mod),
        is_list(file),
        String.starts_with?(Path.expand(List.to_string(file)), prefix) do
      :code.delete(mod)
      :code.soft_purge(mod)
    end

    :ok
  end

  defp run_compile_worker(abs_path, dir, timeout_ms) do
    {pid, ref} =
      spawn_monitor(fn ->
        result =
          case Kernel.ParallelCompiler.compile_to_path([abs_path], dir, return_diagnostics: true) do
            {:ok, modules, _warnings} ->
              {:ok, for(module <- modules, do: {module, File.read!(beam(dir, module))})}

            {:error, errors, _warnings} ->
              {:error, {:compile, Enum.map(errors, &diagnostic/1)}}
          end

        exit({:compile_result, result})
      end)

    deadline = System.monotonic_time(:millisecond) + timeout_ms
    await_compile(pid, ref, deadline, [])
  end

  defp await_compile(pid, ref, deadline, workers) do
    rem_ms = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:compile_worker, worker} ->
        await_compile(pid, ref, deadline, [worker | workers])

      {:DOWN, ^ref, :process, ^pid, {:compile_result, result}} ->
        result

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:error, {:compile_crashed, reason}}
    after
      rem_ms ->
        kill_compile_tree(pid, ref, workers)
        {:error, :compile_timeout}
    end
  end

  defp kill_compile_tree(coord, coord_ref, workers) do
    monitored =
      case Process.info(coord, :monitors) do
        {:monitors, list} -> for {:process, p} <- list, is_pid(p), do: p
        _ -> []
      end

    all = Enum.uniq([coord | monitored ++ drain_worker_messages(workers)])
    refs = Enum.map(all, &{&1, Process.monitor(&1)})
    Enum.each(all, &Process.exit(&1, :kill))

    Enum.each(refs, fn {p, r} ->
      receive do
        {:DOWN, ^r, :process, ^p, _reason} -> :ok
      end
    end)

    receive do
      {:DOWN, ^coord_ref, :process, ^coord, _reason} -> :ok
    after
      0 -> :ok
    end
  end

  defp drain_worker_messages(acc) do
    receive do
      {:compile_worker, worker} -> drain_worker_messages([worker | acc])
    after
      0 -> acc
    end
  end

  defp beam(dir, module), do: Path.join(dir, "#{module}.beam")

  defp diagnostic(%{message: message, position: position}),
    do: %{message: message, position: position}

  defp load([], _namespace), do: {:ok, []}

  defp load(binaries, namespace) do
    modules = Enum.map(binaries, &elem(&1, 0))
    items = for {module, binary} <- binaries, do: {module, ~c"#{module}.beam", binary}

    with :ok <- check_modules(modules, namespace),
         :ok <- soft_purge(modules),
         :ok <- atomic_load(items) do
      {:ok, modules}
    end
  end

  defp normalize_namespace(nil), do: nil

  defp normalize_namespace(mod) when is_atom(mod),
    do: normalize_namespace(Atom.to_string(mod))

  defp normalize_namespace("Elixir." <> _ = name), do: name

  defp normalize_namespace(name) when is_binary(name) and name != "",
    do: "Elixir." <> name

  defp check_modules(modules, namespace) do
    case Enum.filter(modules, &forbidden_module?(&1, namespace)) do
      [] -> :ok
      forbidden -> {:error, {:forbidden_module, forbidden}}
    end
  end

  defp forbidden_module?(module, namespace) when is_atom(module) do
    name = Atom.to_string(module)
    bare_layer?(name) or not within_namespace?(name, namespace)
  end

  defp bare_layer?("Elixir.Helyx"), do: true
  defp bare_layer?("Elixir.Helyx." <> _), do: true
  defp bare_layer?(_name), do: false

  defp within_namespace?(_name, nil), do: true

  defp within_namespace?(name, prefix) when is_binary(prefix) do
    name == prefix or String.starts_with?(name, prefix <> ".")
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
