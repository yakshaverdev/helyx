defmodule Helyx.ProductSupervisor do
  @moduledoc """
  Single-server live product reload and in-process safe mode (#1169).

  Supervises a product's own children under an isolated supervisor separate from
  the bare `Helyx.Core` / `Hub` / `WebSocket` tree, and manages the product's
  dynamic plugin set in `Helyx.Core`.

  When a product child fails to start, `product_module` is missing,
  `product_module.plugins/0` or `product_module.children/0` raises, or the
  isolated supervisor exceeds its restart intensity, `ProductSupervisor`
  disables product plugins in `Helyx.Core`, stops product children, records a
  sanitized error (including the last failing child's id and exception),
  persists `:state_file` (when configured), invokes `:on_error`, and enters
  `:safe` mode — while bare server plugins and live chat sessions stay up.
  Product `before_tool` hooks stay fail-closed (a crashing hook denies its call
  rather than auto-disabling security hooks); if a broken product hook blocks
  tools, call `enter_safe_mode/1` or restart with `safe_mode: true`.

  `reload/1` performs a zero-downtime project-level `mix compile` into a
  persistent staging `MIX_BUILD_PATH` (via `Helyx.Watchdog`) BEFORE stopping
  product children:

  1. Detects `mix.exs` / `mix.lock` hash changes up front (`:deps_changed`).
  2. Compiles into staging `build_dir` without mutating the live `_build` ebin
     (running full `mix compile` on cold staging build so dependencies compile,
     then `--no-deps-check` on warm incremental reloads).
  3. Enforces namespace safety (refuses `Helyx` / `Helyx.*` and modules outside
     `:namespace`, which defaults to `:product_module` when set).
  4. Stops product children cleanly, verifies `:code.soft_purge/1`
     non-destructively (returning `{:error, {:busy, modules}}` instead of
     hard-purging active sessions), atomically loads changed `.beam`s with
     `:code.atomic_load/1`, publishes validated beams and switches the app code
     path to active ebin, and unloads removed product modules.
  5. Calls `product_module.plugins/0` and `product_module.children/0`, atomically
     swaps product plugins into `Helyx.Core`, and starts the product children.

  Options of `start_link/1`:

    * `:name` - optional GenServer name
    * `:core` - optional `Helyx.Core.name()` whose product plugins are managed
    * `:product_module` - optional product entrypoint module exposing `plugins/0`
      and/or `children/0`
    * `:product_plugins` - fallback static list of product plugin modules (default `[]`)
    * `:children` - fallback static child specs or 0-arity factory (default `[]`)
    * `:project_dir` - optional absolute path to the product Mix project root
    * `:app` - optional OTP application atom of the product (inferred from
      `Application.get_application(product_module)` when omitted)
    * `:build_dir` - optional persistent staging build directory (default
      `<project_dir>/_build/helyx_reload`)
    * `:mix_env` - Mix env string for staging compilation (defaults to
      `Mix.env()` when Mix is running, else `MIX_ENV` or `"dev"`)
    * `:namespace` - optional module prefix restricting reloaded modules
      (defaults to `:product_module` when set; `Helyx.*` is always refused)
    * `:compile_timeout_ms` - compilation timeout in ms (default `120_000`)
    * `:compiler` - `:auto` (default), explicit `mix` path, or `nil`
    * `:safe_mode` - start directly in `:safe` mode (default `false`)
    * `:safe_mode_reason` - optional initial error string when booting in `:safe`
    * `:state_file` - optional path persisting safe mode across restarts
    * `:on_error` - optional 1-arity callback invoked on failure
    * `:max_restarts`, `:max_seconds` - isolated supervisor intensity (defaults `3`, `5`)
  """

  use GenServer

  require Logger

  alias Helyx.ProductSupervisor.Reloader

  @default_compile_timeout_ms 120_000
  @max_error_bytes 4_096

  @secret_patterns [
    {~r/(?i)(\{\s*["']authorization["']\s*,\s*)(?:\[[^\]]*\]|"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*')/,
     "\\1\"[REDACTED]\""},
    {~r/(?i)(authorization["']?\s*(?:=>|[:=])\s*)(?:bearer|basic|token|digest)\s+[^\r\n]+/,
     "\\1[REDACTED]"},
    {~r/(?i)(\bbearer\s+)[A-Za-z0-9._~+\/-]+=*/, "\\1[REDACTED]"},
    {~r/(?i)(\bdigest\s+[^\r\n]*\bresponse\s*=\s*)(?:"(?:[^"\\]|\\.)*"|[^\s,]+)/,
     "\\1[REDACTED]"},
    {~r|([a-z][a-z0-9+.-]*://)[^/\s:@]*:[^/\s@]+@|i, "\\1[REDACTED]@"},
    {~r/\b(?:sk-|pk_(?:live|test)_|ghp_|gho_|ghu_|ghs_|glpat-|xoxb-|xoxp-|AKIA)[A-Za-z0-9_-]{8,}\b/,
     "[REDACTED]"},
    {~r/(?i)((?<!unexpected )["']?(?:api[_-]?key|access[_-]?token|refresh[_-]?token|secret(?:[_-][a-z0-9]+)*|token|password|passwd|authorization|private[_-]?key)["']?\s*(?:=>|[:=])\s*)(?:\[[^\]]*\]|"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|\S+)/,
     "\\1[REDACTED]"}
  ]

  # Only include Exception.message/1 for exceptions whose message does not
  # inspect arbitrary rejected values (unlike MatchError, ArgumentError, KeyError).
  @safe_message_exceptions [
    RuntimeError,
    File.Error,
    CompileError,
    SyntaxError,
    TokenMissingError,
    UndefinedFunctionError,
    Mix.Error
  ]

  @type mode :: :full | :safe
  @type status :: %{
          mode: mode(),
          running: boolean(),
          children: [term()],
          plugins: [module()],
          loaded_modules: [module()],
          project_dir: Path.t() | nil,
          can_reload: boolean(),
          last_error: term()
        }

  @doc "Starts the product supervisor; see the moduledoc for options."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "Returns the current mode, running state, child ids, active product plugins, loaded modules, and last error."
  @spec status(GenServer.server(), timeout()) :: status()
  def status(server, timeout \\ 5_000), do: GenServer.call(server, :status, timeout)

  @doc "Compiles the configured product project and atomically reloads changed modules, plugins, and children."
  @spec reload(GenServer.server(), timeout()) ::
          {:ok, %{loaded: [module()], unloaded: [module()], plugins: [module()]}}
          | {:error, term()}
  def reload(server, timeout \\ :infinity), do: GenServer.call(server, :reload, timeout)

  @doc "Disables product plugins in Core, stops product children, and enters `:safe` mode."
  @spec enter_safe_mode(GenServer.server()) :: :ok | {:error, term()}
  def enter_safe_mode(server), do: GenServer.call(server, :enter_safe_mode, :infinity)

  @doc "Starts product children and re-enables product plugins in Core."
  @spec restart_full(GenServer.server()) :: :ok | {:error, term()}
  def restart_full(server), do: GenServer.call(server, :restart_full, :infinity)

  @doc "Formats and sanitizes a product supervisor or reload error into a concise, bounded string."
  @spec format_error(term()) :: String.t()
  def format_error(reason) do
    case reason do
      {:compile_failed, status, output} ->
        format_compile_error("mix compile exited with status #{status}", output)

      {:compile_timeout, output} ->
        format_compile_error("mix compile timed out", output)

      other ->
        other
        |> sanitize_error()
        |> redact_secrets()
        |> Helyx.Text.cap(@max_error_bytes, :head)
    end
  end

  defp format_compile_error(prefix, ""), do: prefix

  defp format_compile_error(prefix, output) do
    budget = max(@max_error_bytes - byte_size(prefix) - 2, 128)
    tail = output |> redact_secrets() |> Helyx.Text.cap(budget, :tail)
    prefix <> ":\n" <> tail
  end

  defp sanitize_error(nil), do: ""
  defp sanitize_error(text) when is_binary(text), do: text
  defp sanitize_error(:deps_changed), do: "restart required (mix.exs or mix.lock changed)"

  defp sanitize_error(:sources_changed),
    do: "source files changed during compilation; retry reload"

  defp sanitize_error(:compiler_unavailable),
    do: "compilation unavailable (mix or watchdog helper not found)"

  defp sanitize_error(:reload_not_configured),
    do: "live reload is not configured (missing :project_dir or :app)"

  defp sanitize_error({:missing_product_module, mod}),
    do: "product module #{inspect(mod)} is not loaded"

  defp sanitize_error({:busy, mods}),
    do:
      "busy: active session or task still references old code for #{inspect(mods)}; retry after the turn completes"

  defp sanitize_error({:forbidden_namespace, mods}),
    do: "refused to load modules outside allowed product namespace: #{inspect(mods)}"

  defp sanitize_error({:compile_failed, reason}),
    do: "mix compile failed (#{safe_tag(reason)})"

  defp sanitize_error({:child_crashed, id, summary}),
    do: "product child #{safe_id(id)} crashed: #{summary}"

  defp sanitize_error({:product_crashed, reason}),
    do: "product supervisor exited (#{summarize_exit(reason)})"

  defp sanitize_error({:children_start_failed, reason}),
    do: "product children failed to start (#{summarize_exit(reason)})"

  defp sanitize_error({:plugins_callback_failed, reason}),
    do: "product plugins/0 failed (#{summarize_exit(reason)})"

  defp sanitize_error({:children_callback_failed, reason}),
    do: "product children/0 failed (#{summarize_exit(reason)})"

  defp sanitize_error({:plugin_failed, mod, reason}) when is_atom(mod),
    do: "product plugin #{inspect(mod)} failed (#{summarize_exit(reason)})"

  defp sanitize_error({:publish_after_load_failed, reason}),
    do: "failed to publish active ebin after loading new code (#{safe_tag(reason)})"

  defp sanitize_error({:state_file, reason}),
    do: "safe mode state file error (#{safe_tag(reason)})"

  defp sanitize_error({:tool_unavailable, name, reason}) when is_binary(name),
    do: "tool #{name} unavailable: #{safe_text(reason)}"

  defp sanitize_error({:duplicate_tool_name, name}) when is_binary(name),
    do: "duplicate tool name: #{name}"

  defp sanitize_error({:bad_tool_spec, name}) when is_binary(name),
    do: "invalid tool spec: #{name}"

  defp sanitize_error({:plugin_callback_failed, reason}),
    do: "plugin callback failed (#{summarize_exit(reason)})"

  defp sanitize_error({:duplicate_provider_id, id, mods}) when is_binary(id),
    do: "duplicate provider id #{id} (#{inspect_modules(mods)})"

  defp sanitize_error({:mode_violation, iface, mods}) when is_atom(iface),
    do: "mode violation for #{inspect(iface)} (#{inspect_modules(mods)})"

  defp sanitize_error({:requires_restart, mod}) when is_atom(mod),
    do: "restart required for #{inspect(mod)}"

  defp sanitize_error({tag, mod}) when is_atom(tag) and is_atom(mod),
    do: "#{tag}: #{inspect(mod)}"

  defp sanitize_error(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp sanitize_error(other), do: safe_tag(other)

  # Never inspect arbitrary maps, structs, GenServer state terms, or value-dumping
  # exceptions (e.g. MatchError, CaseClauseError, KeyError) that may embed secrets.
  defp summarize_exit({:shutdown, {:failed_to_start_child, id, reason}}),
    do: "child #{safe_id(id)}: #{summarize_exit(reason)}"

  defp summarize_exit({%mod{} = ex, _stack}) when is_exception(ex),
    do: format_exception(mod, ex)

  defp summarize_exit(%mod{} = ex) when is_exception(ex),
    do: format_exception(mod, ex)

  defp summarize_exit({:task_exit, reason}), do: summarize_exit(reason)
  defp summarize_exit({:EXIT, reason}), do: summarize_exit(reason)
  defp summarize_exit({reason, stack}) when is_list(stack), do: summarize_exit(reason)
  defp summarize_exit({:shutdown, reason}), do: "shutdown: #{summarize_exit(reason)}"
  defp summarize_exit(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp summarize_exit(reason) when is_binary(reason), do: reason
  defp summarize_exit({tag, _detail}) when is_atom(tag), do: Atom.to_string(tag)
  defp summarize_exit(_other), do: "unexpected error"

  defp format_exception(mod, ex) when mod in @safe_message_exceptions,
    do: "#{inspect(mod)}: #{Exception.message(ex)}"

  defp format_exception(mod, _ex), do: "#{inspect(mod)} (value omitted)"

  defp safe_text(text) when is_binary(text), do: text
  defp safe_text(other), do: safe_tag(other)

  defp inspect_modules(mods) when is_list(mods) do
    mods |> Enum.filter(&is_atom/1) |> Enum.map_join(", ", &inspect/1)
  end

  defp inspect_modules(_other), do: "modules"

  defp safe_id(id) when is_atom(id), do: inspect(id)
  defp safe_id(id) when is_binary(id), do: id
  defp safe_id(_other), do: "child"

  defp safe_tag(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp safe_tag(%mod{} = ex) when is_exception(ex), do: format_exception(mod, ex)
  defp safe_tag({tag, _}) when is_atom(tag), do: Atom.to_string(tag)
  defp safe_tag(_other), do: "error"

  defp redact_secrets(text) when is_binary(text) do
    Enum.reduce(@secret_patterns, text, fn {pattern, replacement}, acc ->
      Regex.replace(pattern, acc, replacement)
    end)
  end

  # Server

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    product_module = Keyword.get(opts, :product_module)
    project_dir_opt = Keyword.get(opts, :project_dir)

    raw_namespace =
      case Keyword.fetch(opts, :namespace) do
        {:ok, ns} -> ns
        :error -> if(project_dir_opt != nil, do: product_module, else: nil)
      end

    with {:ok, namespace} <- Reloader.normalize_namespace(raw_namespace),
         {:ok, project_dir} <- validate_project_dir(project_dir_opt) do
      app = Keyword.get(opts, :app) || infer_app(product_module)
      build_dir = Keyword.get(opts, :build_dir) || default_build_dir(project_dir)
      state_file = Keyword.get(opts, :state_file)
      module_hashes = Reloader.initial_hashes(app, namespace, build_dir)

      state = %{
        core: Keyword.get(opts, :core),
        product_module: product_module,
        static_plugins: Keyword.get(opts, :product_plugins, []),
        static_children: Keyword.get(opts, :children, []),
        project_dir: project_dir,
        app: app,
        build_dir: build_dir,
        mix_env: Keyword.get_lazy(opts, :mix_env, &default_mix_env/0),
        namespace: namespace,
        compile_timeout_ms: Keyword.get(opts, :compile_timeout_ms, @default_compile_timeout_ms),
        compiler: Keyword.get(opts, :compiler, :auto),
        deps_fingerprint: Reloader.deps_fingerprint(project_dir),
        module_hashes: module_hashes,
        loaded_modules: module_hashes |> Map.keys() |> Enum.sort(),
        active_plugins: [],
        plugin_generation: nil,
        state_file: state_file,
        on_error: Keyword.get(opts, :on_error),
        max_restarts: Keyword.get(opts, :max_restarts, 3),
        max_seconds: Keyword.get(opts, :max_seconds, 5),
        sup: nil,
        child_monitors: %{},
        last_child_crash: nil,
        mode: :safe,
        last_error: nil
      }

      register_with_core(state.core)
      {:ok, boot_product(state, opts)}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call(:status, _from, state) do
    {running, children} = safe_which_children(state.sup)

    reply = %{
      mode: state.mode,
      running: running,
      children: children,
      plugins: state.active_plugins,
      loaded_modules: state.loaded_modules,
      project_dir: state.project_dir,
      can_reload: can_reload?(state),
      last_error: state.last_error
    }

    {:reply, reply, state}
  end

  def handle_call(:enter_safe_mode, _from, state) do
    state = stop_and_disable(state)
    state = %{state | mode: :safe, last_error: "manual"}

    case write_state_file(state.state_file, "manual") do
      :ok -> {:reply, :ok, state}
      {:error, reason} -> {:reply, {:error, {:state_file, reason}}, state}
    end
  end

  def handle_call(:restart_full, _from, state) do
    case start_full(state) do
      {:ok, next} ->
        case remove_state_file(next.state_file) do
          :ok -> {:reply, :ok, next}
          {:error, reason} -> {:reply, {:error, {:state_file, reason}}, next}
        end

      {:error, reason, next} ->
        {:reply, {:error, reason}, enter_safe(next, reason)}
    end
  end

  def handle_call(:reload, _from, state) do
    was_full? = state.mode == :full

    case Reloader.compile_and_plan(state) do
      {:error, reason} ->
        # Compile/deps/namespace failure leaves running product completely untouched.
        {:reply, {:error, reason}, state}

      {:ok, plan} ->
        apply_reload_plan(state, plan, was_full?)
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, state)
      when is_map_key(state.child_monitors, ref) do
    {id, monitors} = Map.pop!(state.child_monitors, ref)
    state = %{state | child_monitors: monitors}

    state =
      if abnormal_exit?(reason) do
        %{state | last_child_crash: {:child_crashed, id, summarize_exit(reason)}}
      else
        state
      end

    {:noreply, refresh_child_monitors(state)}
  end

  def handle_info({:EXIT, pid, reason}, %{sup: pid} = state) when is_pid(pid) do
    cause = state.last_child_crash || {:product_crashed, reason}
    Logger.warning("product supervisor exited: #{format_error(cause)}; entering safe mode")
    next = enter_safe(%{state | sup: nil, child_monitors: %{}, last_child_crash: nil}, cause)
    {:noreply, next}
  end

  def handle_info({:product_plugin_failed, gen, mod, reason}, %{mode: :full} = state) do
    if state.plugin_generation == gen and mod in state.active_plugins,
      do: {:noreply, enter_safe(state, {:plugin_failed, mod, reason})},
      else: {:noreply, state}
  end

  def handle_info({:product_plugin_failed, _gen, _mod, _reason}, state), do: {:noreply, state}
  def handle_info({:EXIT, _other, _reason}, state), do: {:noreply, state}
  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    disable_core_plugins(state.core)
    _ = stop_isolated(state.sup)
    :ok
  end

  # Lifecycle helpers

  defp boot_product(state, opts) do
    case initial_safe_reason(opts, state.state_file) do
      {:safe, reason} ->
        disable_core_plugins(state.core)
        %{state | mode: :safe, last_error: reason, active_plugins: []}

      :full ->
        case start_full(state) do
          {:ok, next} -> next
          {:error, reason, next} -> enter_safe(next, reason)
        end
    end
  end

  defp initial_safe_reason(opts, state_file) do
    cond do
      Keyword.get(opts, :safe_mode, false) ->
        {:safe, Keyword.get(opts, :safe_mode_reason, "safe_mode")}

      is_binary(state_file) and File.exists?(state_file) ->
        {:safe, read_state_file(state_file)}

      true ->
        :full
    end
  end

  defp apply_reload_plan(state, plan, was_full?) do
    # Disable product plugins and stop product children BEFORE loading new code
    # so no live session can dispatch newly loaded product tools without their
    # matching hooks while children are restarting.
    stopped = stop_and_disable(state)

    with :ok <- Reloader.check_soft_purge(plan, stopped.core),
         {:ok, loaded, unloaded} <- Reloader.apply_plan(plan) do
      updated = %{
        stopped
        | module_hashes: plan.all_hashes,
          loaded_modules: plan.all_hashes |> Map.keys() |> Enum.sort()
      }

      finish_reload_start(updated, loaded, unloaded)
    else
      {:error, {:publish_after_load_failed, _} = reason} ->
        still_loaded_removed = Map.take(stopped.module_hashes, plan.removed)
        merged_hashes = Map.merge(still_loaded_removed, plan.all_hashes)

        updated = %{
          stopped
          | module_hashes: merged_hashes,
            loaded_modules: merged_hashes |> Map.keys() |> Enum.sort()
        }

        {:reply, {:error, reason}, enter_safe(updated, reason)}

      {:error, reason} ->
        restored = maybe_restore_after_abort(stopped, was_full?)
        {:reply, {:error, reason}, restored}
    end
  end

  defp finish_reload_start(updated, loaded, unloaded) do
    case start_full(updated) do
      {:ok, next} ->
        reply_reload_started(next, loaded, unloaded)

      {:error, reason, next} ->
        {:reply, {:error, reason}, enter_safe(next, reason)}
    end
  end

  defp reply_reload_started(next, loaded, unloaded) do
    case remove_state_file(next.state_file) do
      :ok ->
        {:reply, {:ok, %{loaded: loaded, unloaded: unloaded, plugins: next.active_plugins}}, next}

      {:error, reason} ->
        {:reply, {:error, {:state_file, reason}}, next}
    end
  end

  defp maybe_restore_after_abort(state, false), do: state

  defp maybe_restore_after_abort(state, true) do
    case start_full(state) do
      {:ok, restored} -> restored
      {:error, restore_err, next} -> enter_safe(next, restore_err)
    end
  end

  defp start_full(state) do
    state = stop_and_disable(state)

    with :ok <- check_product_module(state.product_module),
         {:ok, plugins} <- resolve_plugins(state),
         {:ok, children} <- resolve_children(state),
         {:ok, sup} <- start_isolated(children, state.max_restarts, state.max_seconds),
         {:ok, gen} <- set_core_plugins_or_stop(state.core, plugins, sup) do
      next = %{
        state
        | sup: sup,
          last_child_crash: nil,
          mode: :full,
          last_error: nil,
          active_plugins: plugins,
          plugin_generation: gen
      }

      {:ok, refresh_child_monitors(next)}
    else
      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp set_core_plugins_or_stop(nil, _plugins, _sup), do: {:ok, nil}

  defp set_core_plugins_or_stop(core, plugins, sup) do
    case Helyx.Core.PluginState.set_product_plugins_returning_generation(core, plugins) do
      {:ok, gen} ->
        {:ok, gen}

      {:error, _} = err ->
        _ = stop_isolated(sup)
        err
    end
  end

  defp enter_safe(state, reason) do
    state = stop_and_disable(state)
    formatted = format_error(reason)

    formatted =
      case write_state_file(state.state_file, formatted) do
        :ok ->
          formatted

        {:error, file_err} ->
          Logger.error("failed to persist safe_mode state_file: #{inspect(file_err)}")
          formatted <> " (warning: state_file write failed: #{safe_tag(file_err)})"
      end

    notify_error(state.on_error, reason)
    %{state | mode: :safe, last_error: formatted}
  end

  defp stop_and_disable(state) do
    disable_core_plugins(state.core)
    %{clear_sup(state) | active_plugins: [], plugin_generation: nil}
  end

  defp clear_sup(state) do
    Enum.each(Map.keys(state.child_monitors), &Process.demonitor(&1, [:flush]))
    %{state | sup: stop_isolated(state.sup), child_monitors: %{}, last_child_crash: nil}
  end

  defp check_product_module(nil), do: :ok

  defp check_product_module(mod) when is_atom(mod) do
    if Code.ensure_loaded?(mod), do: :ok, else: {:error, {:missing_product_module, mod}}
  end

  defp check_product_module(other), do: {:error, {:missing_product_module, other}}

  defp resolve_plugins(%{product_module: mod, static_plugins: fallback}) do
    if is_atom(mod) and mod != nil and function_exported?(mod, :plugins, 0) do
      case mod.plugins() do
        list when is_list(list) -> {:ok, list}
        other -> {:error, {:invalid_product_plugins, safe_tag(other)}}
      end
    else
      {:ok, fallback}
    end
  rescue
    e -> {:error, {:plugins_callback_failed, summarize_exit(e)}}
  catch
    kind, reason -> {:error, {:plugins_callback_failed, "#{kind}: #{summarize_exit(reason)}"}}
  end

  defp resolve_children(%{product_module: mod, static_children: fallback}) do
    cond do
      is_atom(mod) and mod != nil and function_exported?(mod, :children, 0) ->
        check_children(mod.children())

      is_function(fallback, 0) ->
        check_children(fallback.())

      true ->
        check_children(fallback)
    end
  rescue
    e -> {:error, {:children_callback_failed, summarize_exit(e)}}
  catch
    kind, reason -> {:error, {:children_callback_failed, "#{kind}: #{summarize_exit(reason)}"}}
  end

  defp check_children(list) when is_list(list), do: {:ok, list}
  defp check_children(other), do: {:error, {:invalid_product_children, safe_tag(other)}}

  defp register_with_core(nil), do: :ok

  defp register_with_core(core) do
    Helyx.Core.PluginState.register_product_supervisor(core, self())
  rescue
    ArgumentError -> :ok
  end

  defp disable_core_plugins(nil), do: :ok

  defp disable_core_plugins(core) do
    case Helyx.Core.disable_product_plugins(core) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("failed to disable product plugins in Core: #{format_error(reason)}")
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  defp start_isolated(children, max_restarts, max_seconds) do
    case Supervisor.start_link(children,
           strategy: :one_for_one,
           max_restarts: max_restarts,
           max_seconds: max_seconds
         ) do
      {:ok, pid} -> {:ok, pid}
      {:error, reason} -> {:error, {:children_start_failed, reason}}
    end
  rescue
    e -> {:error, {:children_start_failed, e}}
  catch
    kind, reason -> {:error, {:children_start_failed, {kind, reason}}}
  end

  defp stop_isolated(nil), do: nil

  defp stop_isolated(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        # Wait for each child's configured shutdown timeout rather than cutting off early.
        Supervisor.stop(pid, :shutdown, :infinity)
      catch
        :exit, _ -> :ok
      end
    end

    flush_exit(pid)
    nil
  end

  defp safe_which_children(nil), do: {false, []}

  defp safe_which_children(pid) when is_pid(pid) do
    children = for {id, _child, _type, _mods} <- Supervisor.which_children(pid), do: id
    {true, children}
  catch
    :exit, _ -> {false, []}
  end

  defp refresh_child_monitors(%{sup: nil} = state), do: state

  defp refresh_child_monitors(%{sup: sup, child_monitors: monitors} = state) do
    monitored_ids = MapSet.new(Map.values(monitors))

    new_monitors =
      try do
        for {id, pid, _type, _mods} <- Supervisor.which_children(sup),
            is_pid(pid),
            not MapSet.member?(monitored_ids, id),
            into: monitors do
          {Process.monitor(pid), id}
        end
      catch
        :exit, _ -> monitors
      end

    %{state | child_monitors: new_monitors}
  end

  defp abnormal_exit?(:normal), do: false
  defp abnormal_exit?(:shutdown), do: false
  defp abnormal_exit?({:shutdown, _}), do: false
  defp abnormal_exit?(_reason), do: true

  defp flush_exit(pid) do
    receive do
      {:EXIT, ^pid, _} -> :ok
    after
      0 -> :ok
    end
  end

  defp notify_error(fun, reason) when is_function(fun, 1) do
    fun.(reason)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp notify_error(_other, _reason), do: :ok

  # Config & state file helpers

  defp validate_project_dir(nil), do: {:ok, nil}

  defp validate_project_dir(dir) when is_binary(dir) and dir != "" do
    if Path.type(dir) == :absolute and not String.contains?(dir, <<0>>),
      do: {:ok, Path.expand(dir)},
      else: {:error, {:invalid_project_dir, dir}}
  end

  defp validate_project_dir(other), do: {:error, {:invalid_project_dir, other}}

  defp infer_app(nil), do: nil
  defp infer_app(mod) when is_atom(mod), do: Application.get_application(mod)

  defp default_build_dir(nil), do: nil
  defp default_build_dir(project_dir), do: Path.join([project_dir, "_build", "helyx_reload"])

  defp default_mix_env do
    if Process.whereis(Mix.State) != nil and Code.ensure_loaded?(Mix) and
         function_exported?(Mix, :env, 0) do
      Atom.to_string(Mix.env())
    else
      System.get_env("MIX_ENV") || "dev"
    end
  end

  defp write_state_file(nil, _reason), do: :ok

  defp write_state_file(path, reason) when is_binary(path) do
    path = Path.expand(path)
    tmp = "#{path}.tmp-#{System.unique_integer([:positive])}"
    payload = JSON.encode!(%{"reason" => reason, "recorded_at" => System.os_time(:second)})

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- write_private_file(tmp, payload),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, _} = err ->
        File.rm(tmp)
        err
    end
  end

  defp write_private_file(path, data) do
    with {:ok, io} <- File.open(path, [:write, :exclusive, :binary]) do
      try do
        with :ok <- File.chmod(path, 0o600), do: IO.binwrite(io, data)
      after
        File.close(io)
      end
    end
  end

  defp read_state_file(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, %{"reason" => reason}} when is_binary(reason) <- JSON.decode(raw) do
      reason |> redact_secrets() |> Helyx.Text.cap(@max_error_bytes, :head)
    else
      _other -> "safe mode state file present (unreadable)"
    end
  end

  defp can_reload?(state) do
    is_binary(state.project_dir) and not is_nil(state.app) and
      match?({:ok, _}, Reloader.resolve_compiler(state.compiler))
  end

  defp remove_state_file(nil), do: :ok

  defp remove_state_file(path) do
    case File.rm(Path.expand(path)) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
