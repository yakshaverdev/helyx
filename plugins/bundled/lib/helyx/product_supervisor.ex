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

  `reload_module/2` compiles the file to a temporary folder first, refuses
  modules under the bare-layer `Helyx` namespace (and outside `:namespace`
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
    * `:plugin_replacements` - `{original, replacement}` plugin pairs whose
      replacements are swapped back to `original` in `:safe` mode and restored
      in `:full` mode (default `[]`)
    * `:namespace` - optional module prefix (atom or string, e.g. `MyProduct`)
      restricting `reload_module/2` to modules equal to or under that prefix
      (bare-layer `Helyx.*` modules are always refused)
    * `:compile_timeout_ms` - maximum milliseconds allowed for a
      `reload_module/2` compilation before it is aborted (default `30_000`)
    * `:safe_mode` - start with no product child running and product plugins
      disabled (default `false`)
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
  Compiles trusted local source `file_path` in isolation, verifies no process
  still references old code with `:code.soft_purge/1`, and loads the compiled
  modules atomically with `:code.atomic_load/1`. Declared `defmodule` aliases
  are checked against the bare-layer `Helyx` exclusion and `:namespace` before
  compilation, and compiled module names are checked again before loading. A
  syntax, namespace, compile, busy-old-code, or atomic-load error leaves the
  currently loaded code untouched and returns `{:error, reason}`.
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
      plugin_replacements: Keyword.get(opts, :plugin_replacements, []),
      namespace: normalize_namespace(Keyword.get(opts, :namespace)),
      compile_timeout_ms: Keyword.get(opts, :compile_timeout_ms, @default_compile_timeout_ms),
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
    case reload(file_path, state.compile_timeout_ms, state.namespace) do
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

  # Late tracer report arriving after compile cleanup.
  def handle_info({:compile_worker, _pid}, state), do: {:noreply, state}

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
  defp disable_product_plugins(%{product_plugins: [], plugin_replacements: []}), do: :ok

  defp disable_product_plugins(%{
         core: core,
         product_plugins: plugins,
         plugin_replacements: replacements
       }) do
    disable = Enum.uniq(plugins ++ Enum.map(replacements, &elem(&1, 1)))
    enable = Enum.uniq(Enum.map(replacements, &elem(&1, 0))) -- disable

    case Helyx.Core.swap_plugins(core, disable, enable) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "product supervisor: failed to restore original plugins #{inspect(enable)} (#{reason_summary(reason)}); disabling product plugins only"
        )

        Helyx.Core.disable_plugins(core, disable)
    end
  rescue
    ArgumentError -> :ok
  end

  defp enable_product_plugins(%{core: nil}), do: :ok
  defp enable_product_plugins(%{product_plugins: [], plugin_replacements: []}), do: :ok

  defp enable_product_plugins(%{
         core: core,
         product_plugins: plugins,
         plugin_replacements: replacements
       }) do
    enable = Enum.uniq(plugins ++ Enum.map(replacements, &elem(&1, 1)))
    disable = Enum.uniq(Enum.map(replacements, &elem(&1, 0))) -- enable
    Helyx.Core.swap_plugins(core, disable, enable)
  rescue
    ArgumentError -> {:error, :core_not_running}
  end

  defp child_ids(nil), do: []

  defp child_ids(sup),
    do: for({id, _pid, _type, _modules} <- Supervisor.which_children(sup), do: id)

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

  defp error_summary({tag, inner}) when is_atom(tag), do: "#{tag}: #{reason_summary(inner)}"
  defp error_summary(other), do: reason_summary(other)

  defp reason_summary({:shutdown, {:failed_to_start_child, id, reason}}) do
    "failed_to_start_child(#{id_summary(id)}): #{reason_summary(reason)}"
  end

  defp reason_summary(%mod{}), do: inspect(mod)
  defp reason_summary(atom) when is_atom(atom), do: inspect(atom)
  defp reason_summary({tag, inner}) when is_atom(tag), do: "#{tag}: #{reason_summary(inner)}"

  defp reason_summary(tuple) when is_tuple(tuple) and tuple_size(tuple) > 0,
    do: reason_summary(elem(tuple, 0))

  defp reason_summary(_other), do: "term"

  defp id_summary(id) when is_atom(id), do: inspect(id)
  defp id_summary(_id), do: "child"

  defp reload(file_path, timeout_ms, namespace) do
    abs_path = Path.expand(file_path)

    with {:ok, source} <- File.read(abs_path),
         {:ok, quoted} <- Code.string_to_quoted(source, file: abs_path),
         :ok <- check_ast_modules(quoted, namespace),
         {:ok, binaries} <- compile(abs_path, source, timeout_ms),
         {:ok, modules} <- load(binaries, namespace) do
      {:ok, modules}
    else
      {:error, {meta, message, token}} -> {:error, {:syntax, meta, message, token}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp check_ast_modules(quoted, namespace) do
    quoted
    |> declared_modules(nil, %{})
    |> Enum.uniq()
    |> check_modules(namespace)
  end

  defp declared_modules({:__block__, _meta, exprs}, parent, aliases) when is_list(exprs) do
    {mods, _aliases} =
      Enum.flat_map_reduce(exprs, aliases, fn
        {:alias, _meta, args}, acc ->
          {declared_modules(args, parent, acc), apply_alias(args, parent, acc)}

        expr, acc ->
          {declared_modules(expr, parent, acc), acc}
      end)

    mods
  end

  defp declared_modules({:defmodule, _meta, [alias_ast, opts]}, parent, aliases) do
    mod = resolve_defmodule_target(alias_ast, parent, aliases)
    body = if Keyword.keyword?(opts), do: Keyword.get(opts, :do), else: opts
    [mod | declared_modules(body, mod, aliases)]
  end

  defp declared_modules({_form, _meta, args}, parent, aliases) when is_list(args),
    do: Enum.flat_map(args, &declared_modules(&1, parent, aliases))

  defp declared_modules(list, parent, aliases) when is_list(list),
    do: Enum.flat_map(list, &declared_modules(&1, parent, aliases))

  defp declared_modules({left, right}, parent, aliases),
    do: declared_modules(left, parent, aliases) ++ declared_modules(right, parent, aliases)

  defp declared_modules(_other, _parent, _aliases), do: []

  defp apply_alias([target], parent, aliases), do: apply_alias([target, []], parent, aliases)

  defp apply_alias([{{:., _, [prefix_ast, :{}]}, _, items}, opts], parent, aliases)
       when is_list(items) and is_list(opts) do
    if Keyword.keyword?(opts) and not Keyword.has_key?(opts, :as) do
      case resolve_alias_expr(prefix_ast, parent, aliases) do
        :dynamic -> Map.put(aliases, :__dynamic__, true)
        prefix -> apply_multi_alias(items, prefix, aliases)
      end
    else
      Map.put(aliases, :__dynamic__, true)
    end
  end

  defp apply_alias([target_ast, opts], parent, aliases) when is_list(opts) do
    if Keyword.keyword?(opts) do
      target = resolve_alias_expr(target_ast, parent, aliases)

      case resolve_alias_as(opts, target_ast, target) do
        {:ok, key} -> Map.put(aliases, key, target)
        :dynamic -> Map.put(aliases, :__dynamic__, true)
      end
    else
      Map.put(aliases, :__dynamic__, true)
    end
  end

  defp apply_alias([_target, _opts], _parent, aliases),
    do: Map.put(aliases, :__dynamic__, true)

  defp apply_alias(_other, _parent, aliases), do: aliases

  defp apply_multi_alias(items, prefix, aliases) do
    Enum.reduce(items, aliases, fn
      {:__aliases__, _, [first | _] = parts}, acc when first != :"Elixir" ->
        if Enum.all?(parts, &is_atom/1) do
          Map.put(acc, List.last(parts), concat_module(prefix, parts))
        else
          Map.put(acc, :__dynamic__, true)
        end

      {{:., _, [{:__aliases__, _, [first | _] = parts}, :{}]}, _, nested}, acc
      when first != :"Elixir" and is_list(nested) ->
        if Enum.all?(parts, &is_atom/1) do
          apply_multi_alias(nested, concat_module(prefix, parts), acc)
        else
          Map.put(acc, :__dynamic__, true)
        end

      _other, acc ->
        Map.put(acc, :__dynamic__, true)
    end)
  end

  defp resolve_alias_expr({:__aliases__, _, [:"Elixir" | rest]}, _parent, _aliases)
       when rest != [] do
    if Enum.all?(rest, &is_atom/1), do: Module.concat(rest), else: :dynamic
  end

  defp resolve_alias_expr({:__aliases__, _, [{:__MODULE__, _, nil} | rest]}, parent, _aliases)
       when parent not in [nil, :dynamic] do
    if Enum.all?(rest, &is_atom/1), do: concat_module(parent, rest), else: :dynamic
  end

  defp resolve_alias_expr({:__aliases__, _, [first | rest]}, _parent, aliases)
       when is_atom(first) and first != :"Elixir" do
    if Enum.all?(rest, &is_atom/1), do: expand_aliased(first, rest, aliases), else: :dynamic
  end

  defp resolve_alias_expr({:__MODULE__, _, nil}, parent, _aliases)
       when parent not in [nil, :dynamic],
       do: parent

  defp resolve_alias_expr(mod, _parent, _aliases)
       when is_atom(mod) and mod not in [nil, true, false, :dynamic],
       do: mod

  defp resolve_alias_expr(_other, _parent, _aliases), do: :dynamic

  defp resolve_alias_as(opts, target_ast, target) do
    case Keyword.fetch(opts, :as) do
      {:ok, {:__aliases__, _, [as_atom]}} when is_atom(as_atom) and as_atom != :"Elixir" ->
        {:ok, as_atom}

      {:ok, {:__aliases__, _, [:"Elixir", as_atom]}} when is_atom(as_atom) ->
        {:ok, as_atom}

      {:ok, as_mod} when is_atom(as_mod) ->
        case String.split(Atom.to_string(as_mod), ".") do
          ["Elixir", single] when single != "" -> {:ok, String.to_atom(single)}
          _other -> :dynamic
        end

      {:ok, _other} ->
        :dynamic

      :error ->
        default_alias_as(target_ast, target)
    end
  end

  defp default_alias_as(_target_ast, :dynamic), do: :dynamic

  defp default_alias_as({:__aliases__, _, parts}, _target) when parts != [] do
    case List.last(parts) do
      last when is_atom(last) and last != :"Elixir" -> {:ok, last}
      _other -> :dynamic
    end
  end

  defp default_alias_as(_target_ast, target) when is_atom(target) do
    if String.starts_with?(Atom.to_string(target), "Elixir.") do
      {:ok, target |> Module.split() |> List.last() |> String.to_atom()}
    else
      :dynamic
    end
  end

  # Elixir only expands lexical aliases on top-level defmodule; nested
  # defmodule always prepends the enclosing parent unless prefixed with Elixir.
  defp resolve_defmodule_target({:__aliases__, _, [first | rest]}, parent, _aliases)
       when parent != nil and is_atom(first) and first != :"Elixir" do
    if parent != :dynamic and Enum.all?(rest, &is_atom/1),
      do: concat_module(parent, [first | rest]),
      else: :dynamic
  end

  defp resolve_defmodule_target(alias_ast, parent, aliases),
    do: resolve_alias_expr(alias_ast, parent, aliases)

  defp expand_aliased(first, rest, aliases) do
    case Map.fetch(aliases, first) do
      {:ok, :dynamic} ->
        :dynamic

      {:ok, target} ->
        concat_module(target, rest)

      :error ->
        if Map.get(aliases, :__dynamic__, false),
          do: :dynamic,
          else: Module.concat([first | rest])
    end
  end

  defp concat_module(base, []), do: base
  defp concat_module(base, parts), do: Module.concat([base | parts])

  # Compile the exact checked source in-VM inside a temporary folder so reloaded
  # modules see the running VM's code, `Application.compile_env/3`, and
  # `Mix.env()`, while staging avoids TOCTOU re-reads of `abs_path`,
  # `CompileGuard` blocks any `@compile` autoload option (including computed
  # attributes and `@before_compile` callbacks) ahead of `soft_purge/1` +
  # `atomic_load/1`, and a monitored worker enforces `timeout_ms`.
  defp compile(abs_path, source, timeout_ms) do
    dir = Path.join(System.tmp_dir!(), "helyx-reload-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    try do
      staged = Path.expand(Path.join(dir, Path.basename(abs_path)))
      File.write!(staged, source)

      :global.trans({{__MODULE__, :compile}, self()}, fn ->
        compile_guarded(staged, dir, timeout_ms)
      end)
    after
      File.rm_rf!(dir)
    end
  end

  defp compile_guarded(staged, dir, timeout_ms) do
    prev_tracers = Code.get_compiler_option(:tracers)
    CompileGuard.set_target(staged, self())
    Code.put_compiler_option(:tracers, [CompileGuard | prev_tracers])

    try do
      run_compile_worker(staged, dir, timeout_ms)
    after
      Code.put_compiler_option(:tracers, prev_tracers)
      CompileGuard.clear_target()
      drain_worker_messages([])
    end
  end

  defp run_compile_worker(staged, dir, timeout_ms) do
    {pid, ref} =
      spawn_monitor(fn ->
        result =
          case Kernel.ParallelCompiler.compile_to_path([staged], dir, return_diagnostics: true) do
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

  defp forbidden_module?(:dynamic, _namespace), do: true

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
