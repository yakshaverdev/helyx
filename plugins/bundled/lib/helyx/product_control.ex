defmodule Helyx.ProductControl do
  @moduledoc """
  Shared server-side control plane over `Helyx.ProductSupervisor` and packaged
  versioned Helyx guides.

  Used by `Helyx.Tool.Product` (in-session LLM calls), `Helyx.ProductControl.Extension`
  (`product.*` WebSocket wire ops), and `Helyx.ProductControl.Plug` (loopback
  `POST /control` for `helyx status`, `helyx reload`, and `helyx mcp`).
  """

  alias Helyx.ProductControl.ApiDoc
  alias Helyx.ProductSupervisor
  alias Helyx.Transport.WebSocket.{Ops, ProductExtensions}

  @guide_files %{
    "extend" => "extend.md",
    "ui_screens" => "ui_screens.md",
    "reload_and_safety" => "reload_and_safety.md"
  }

  @guide_topics ["extend", "ui_screens", "reload_and_safety"]

  @guide_api_modules %{
    "extend" => [
      Helyx.Tool,
      Helyx.Hook,
      Helyx.Transport.WebSocket.Extension,
      Helyx.Changes,
      Helyx.DB,
      Helyx.DB.Server,
      Helyx.ProductDB
    ],
    "reload_and_safety" => [Helyx.ProductSupervisor],
    "ui_screens" => [Helyx.UI, Helyx.UI.Screen, Helyx.UI.Extension]
  }

  @api_modules %{
    "Helyx.Tool" => Helyx.Tool,
    "Helyx.Hook" => Helyx.Hook,
    "Helyx.Hub" => Helyx.Hub,
    "Helyx.Tool.Skill" => Helyx.Tool.Skill,
    "Helyx.Transport.WebSocket.Extension" => Helyx.Transport.WebSocket.Extension,
    "Helyx.Changes" => Helyx.Changes,
    "Helyx.DB" => Helyx.DB,
    "Helyx.DB.Server" => Helyx.DB.Server,
    "Helyx.ProductDB" => Helyx.ProductDB,
    "Helyx.ProductDB.Extension" => Helyx.ProductDB.Extension,
    "Helyx.ProductSupervisor" => Helyx.ProductSupervisor,
    "Helyx.UI" => Helyx.UI,
    "Helyx.UI.Screen" => Helyx.UI.Screen,
    "Helyx.UI.Extension" => Helyx.UI.Extension
  }

  @api_module_names @api_modules |> Map.keys() |> Enum.sort()

  @doc "Returns the supported versioned guide topic names."
  @spec guide_topics() :: [String.t()]
  def guide_topics, do: @guide_topics

  @doc "Returns allowlisted framework API module names accepted by `read_guide/1`."
  @spec api_modules() :: [String.t()]
  def api_modules, do: @api_module_names

  @doc "Returns all valid targets accepted by `read_guide/1` (guide topics and API modules)."
  @spec valid_guide_targets() :: [String.t()]
  def valid_guide_targets, do: @guide_topics ++ @api_module_names

  @doc "Returns true when `core` has a `:product_tool` supervisor configured."
  @spec configured?(Helyx.Core.name() | nil) :: boolean()
  def configured?(core) do
    case supervisor_and_config(core) do
      {:ok, _sup, _cfg} -> true
      {:error, _} -> false
    end
  end

  @doc "Reads a packaged versioned Helyx guide or live BEAM API reference for an allowlisted `Helyx.*` module."
  @spec read_guide(term()) :: {:ok, String.t()} | {:error, String.t()}
  def read_guide(topic) when is_binary(topic) do
    cond do
      Map.has_key?(@guide_files, topic) ->
        read_packaged_guide(topic)

      Map.has_key?(@api_modules, topic) ->
        read_api_module(topic, Map.fetch!(@api_modules, topic))

      true ->
        {:error,
         "unknown guide topic #{inspect(topic)}; expected one of: #{Enum.join(@guide_topics, ", ")} " <>
           "(or API module: #{Enum.join(@api_module_names, ", ")})"}
    end
  end

  def read_guide(_other) do
    {:error,
     ~s|missing required "topic" for action "guide"; expected one of: #{Enum.join(@guide_topics, ", ")}|}
  end

  defp read_packaged_guide(topic) do
    filename = Map.fetch!(@guide_files, topic)
    path = Path.join([Application.app_dir(:helyx_plugins, "priv/guides"), filename])

    case File.read(path) do
      {:ok, content} ->
        parts =
          [
            String.trim_trailing(content),
            guide_extra_section(topic),
            @guide_api_modules |> Map.get(topic, []) |> ApiDoc.render_modules()
          ]
          |> Enum.reject(&is_nil/1)

        {:ok, Enum.join(parts, "\n\n") <> "\n"}

      {:error, reason} ->
        {:error, "could not read guide #{topic}: #{inspect(reason)}"}
    end
  end

  defp guide_extra_section("ui_screens") do
    catalog = Helyx.UI.catalog()

    """
    ## Helyx.UI Catalog (v#{catalog["version"]})

    ```json
    #{JSON.encode!(catalog)}
    ```
    """
    |> String.trim_trailing()
  end

  defp guide_extra_section(_topic), do: nil

  defp read_api_module(name, mod) do
    case ApiDoc.render_module(mod) do
      {:ok, doc} -> {:ok, doc <> "\n"}
      {:error, :unavailable} -> {:error, "BEAM docs unavailable for #{name} in this build"}
    end
  end

  defp available_api_modules do
    Enum.filter(@api_module_names, fn name ->
      ApiDoc.available?(Map.fetch!(@api_modules, name))
    end)
  end

  @doc "Returns normalized runtime status, source/reload capability, and package versions."
  @spec status(Helyx.Core.name() | nil) :: {:ok, map()} | {:error, String.t()}
  def status(core) do
    with {:ok, sup, cfg} <- supervisor_and_config(core),
         {:ok, status} <- call_supervisor(fn -> ProductSupervisor.status(sup) end) do
      app = Keyword.get(cfg, :app)
      source_dir = status.project_dir || Keyword.get(cfg, :source_dir)

      {:ok,
       %{
         "app" => if(is_atom(app) and not is_nil(app), do: Atom.to_string(app), else: app),
         "mode" => Atom.to_string(status.mode),
         "running" => status.running,
         "reloading" => status.reloading,
         "source_dir" => source_dir,
         "can_reload" => status.can_reload,
         "guide_topics" => @guide_topics,
         "api_modules" => available_api_modules(),
         "versions" => runtime_versions(app),
         "children" => Enum.map(status.children, &inspect/1),
         "plugins" => Enum.map(status.plugins, &inspect/1),
         "wire_extensions" => Enum.map(status.wire_extensions, &inspect/1),
         "ui" => format_ui_status(status.ui),
         "last_error" => format_optional_error(status.last_error)
       }}
    end
  end

  @doc "Returns compiled Web Surface metadata summary from `ProductSupervisor`, or `nil` when unconfigured."
  @spec web_surfaces(Helyx.Core.name() | nil) :: map() | nil
  def web_surfaces(core) do
    with {:ok, sup, _cfg} <- supervisor_and_config(core),
         {:ok, summary} <- call_supervisor(fn -> ProductSupervisor.web_surfaces(sup) end) do
      summary
    else
      _ -> nil
    end
  end

  @doc "Returns a compiled Web Surface bundle by `screen_id` (and optional `entry` / `have`), or `nil`."
  @spec web_surface(Helyx.Core.name() | nil, String.t(), keyword()) :: map() | nil
  def web_surface(core, screen_id, opts \\ []) do
    with {:ok, sup, _cfg} <- supervisor_and_config(core),
         {:ok, bundle} <-
           call_supervisor(fn -> ProductSupervisor.web_surface(sup, screen_id, opts) end) do
      bundle
    else
      _ -> nil
    end
  end

  @doc "Compiles the product project and atomically reloads changed modules, plugins, children, and/or Desktop UI."
  @spec reload(Helyx.Core.name() | nil, keyword()) :: {:ok, map()} | {:error, String.t()}
  def reload(core, opts \\ []) do
    with {:ok, scope} <- parse_reload_scope(Keyword.get(opts, :scope, "all")),
         {:ok, sup, _cfg} <- supervisor_and_config(core),
         {:ok, result} <-
           call_supervisor(fn -> ProductSupervisor.reload(sup, scope: scope) end) do
      case result do
        {:ok, %{loaded: loaded, unloaded: unloaded, plugins: plugins, ui: ui}} ->
          {:ok,
           %{
             "loaded" => Enum.map(loaded, &inspect/1),
             "unloaded" => Enum.map(unloaded, &inspect/1),
             "plugins" => Enum.map(plugins, &inspect/1),
             "ui" => format_ui_status(ui)
           }}

        {:error, reason} ->
          {:error, "reload failed: #{ProductSupervisor.format_error(reason)}"}
      end
    end
  end

  defp format_ui_status(%{status: status, sha: sha, surfaces: surfaces, error: error}) do
    %{
      "status" => Atom.to_string(status),
      "sha" => sha,
      "surfaces" => surfaces,
      "error" => error
    }
  end

  defp format_ui_status(%{status: status, sha: sha, error: error}) do
    %{
      "status" => Atom.to_string(status),
      "sha" => sha,
      "surfaces" => %{},
      "error" => error
    }
  end

  defp parse_reload_scope(nil), do: {:ok, :all}
  defp parse_reload_scope(:all), do: {:ok, :all}
  defp parse_reload_scope(:server), do: {:ok, :server}
  defp parse_reload_scope(:ui), do: {:ok, :ui}
  defp parse_reload_scope("all"), do: {:ok, :all}
  defp parse_reload_scope("server"), do: {:ok, :server}
  defp parse_reload_scope("ui"), do: {:ok, :ui}

  defp parse_reload_scope(other) do
    {:error, "invalid reload scope #{inspect(other)}; expected one of: all, server, ui"}
  end

  @doc "Stops product children, disables product plugins, and persists safe mode."
  @spec enter_safe_mode(Helyx.Core.name() | nil) :: {:ok, map()} | {:error, String.t()}
  def enter_safe_mode(core) do
    with {:ok, sup, _cfg} <- supervisor_and_config(core),
         {:ok, result} <- call_supervisor(fn -> ProductSupervisor.enter_safe_mode(sup) end) do
      case result do
        :ok ->
          {:ok, %{"mode" => "safe", "message" => "Entered safe mode."}}

        {:error, reason} ->
          {:error,
           "entered safe mode in memory, but failed to persist state: #{ProductSupervisor.format_error(reason)}"}
      end
    end
  end

  @doc "Restarts product children and re-enables product plugins in full mode."
  @spec restart_full(Helyx.Core.name() | nil) :: {:ok, map()} | {:error, String.t()}
  def restart_full(core) do
    with {:ok, sup, _cfg} <- supervisor_and_config(core),
         {:ok, result} <- call_supervisor(fn -> ProductSupervisor.restart_full(sup) end) do
      case result do
        :ok ->
          {:ok, %{"mode" => "full", "message" => "Restarted in full mode."}}

        {:error, reason} ->
          {:error, "restart_full failed: #{ProductSupervisor.format_error(reason)}"}
      end
    end
  end

  @doc "Lists live product-owned `wire_extensions` operations and parameter schemas."
  @spec ops(Helyx.Core.name() | nil) :: {:ok, map()} | {:error, String.t()}
  def ops(core) do
    with {:ok, _sup, _cfg} <- supervisor_and_config(core) do
      {:ok, %{"ops" => list_product_ops(core)}}
    end
  end

  defp list_product_ops(core) do
    case ProductExtensions.get(core) do
      {_gen, %{ops: op_map}} ->
        op_map
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.map(&format_op_entry/1)

      nil ->
        []
    end
  end

  defp format_op_entry({name, spec}) do
    %{
      "name" => name,
      "access" => Atom.to_string(spec.access),
      "params" => format_param_specs(spec.params)
    }
  end

  @doc "Invokes a live product-owned `wire_extensions` operation with validated parameters."
  @spec invoke(Helyx.Core.name() | nil, String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, :bad_params | :forbidden | :unavailable | :failed, String.t()}
  def invoke(core, op, params, opts \\ [])

  def invoke(core, op, params, opts) when is_binary(op) and is_map(params) do
    authorize = Keyword.get(opts, :authorize, fn _access, _params -> :ok end)

    with {:ok, _sup, _cfg} <- wrap_failed_check(supervisor_and_config(core)),
         {:ok, gen, spec} <- fetch_product_op(core, op),
         {:ok, values} <- cast_product_params(core, spec.params, params),
         :ok <- authorize.(spec.access, params) do
      run_product_op(core, gen, op, spec, values)
    end
  end

  def invoke(_core, _op, _params, _opts) do
    {:error, :bad_params, ~s|expected "op" string and optional "params" object|}
  end

  @doc ~s|Dispatches a structured control request map ("action", optional "topic"/"op"/"params").|
  @spec dispatch(Helyx.Core.name() | nil, map(), keyword()) ::
          {:ok, map()} | {:error, :bad_params | :forbidden | :unavailable | :failed, String.t()}
  def dispatch(core, params, opts \\ [])

  def dispatch(_core, %{"action" => "guide"} = params, _opts) do
    topic = Map.get(params, "topic")

    case read_guide(topic) do
      {:ok, content} -> {:ok, %{"topic" => topic, "content" => content}}
      {:error, reason} -> {:error, :bad_params, reason}
    end
  end

  def dispatch(core, %{"action" => "status"}, _opts), do: wrap_failed(status(core))

  def dispatch(core, %{"action" => "reload"} = req, _opts) do
    case parse_reload_scope(Map.get(req, "scope")) do
      {:ok, scope} -> wrap_failed(reload(core, scope: scope))
      {:error, reason} -> {:error, :bad_params, reason}
    end
  end

  def dispatch(core, %{"action" => "reload_scoped"} = req, _opts) do
    case Map.get(req, "scope") do
      scope when scope in ["all", "server", "ui"] ->
        {:ok, atom_scope} = parse_reload_scope(scope)
        wrap_failed(reload(core, scope: atom_scope))

      other ->
        {:error, :bad_params,
         "invalid reload scope #{inspect(other)}; expected one of: all, server, ui"}
    end
  end

  def dispatch(core, %{"action" => "enter_safe_mode"}, _opts),
    do: wrap_failed(enter_safe_mode(core))

  def dispatch(core, %{"action" => "restart_full"}, _opts), do: wrap_failed(restart_full(core))
  def dispatch(core, %{"action" => "ops"}, _opts), do: wrap_failed(ops(core))

  def dispatch(core, %{"action" => "invoke"} = req, opts) do
    op = Map.get(req, "op")
    op_params = Map.get(req, "params", %{})
    invoke(core, op, op_params, opts)
  end

  def dispatch(_core, %{"action" => action}, _opts) do
    {:error, :bad_params,
     "unknown action #{inspect(action)}; expected one of: status, guide, reload, enter_safe_mode, restart_full, ops, invoke"}
  end

  def dispatch(_core, _params, _opts), do: {:error, :bad_params, ~s|missing required "action"|}

  defp wrap_failed({:ok, result}), do: {:ok, result}
  defp wrap_failed({:error, reason}), do: {:error, :failed, reason}

  defp wrap_failed_check({:ok, _, _} = ok), do: ok
  defp wrap_failed_check({:error, reason}), do: {:error, :failed, reason}

  defp fetch_product_op(core, op) do
    with {gen, %{ops: op_map}} <- ProductExtensions.get(core),
         {:ok, spec} <- Map.fetch(op_map, op) do
      {:ok, gen, spec}
    else
      _ -> {:error, :bad_params, "unknown product operation #{inspect(op)}"}
    end
  end

  defp cast_product_params(core, spec_params, params) do
    case Ops.cast_params(core, spec_params, params) do
      {:ok, values} -> {:ok, values}
      :bad_params -> {:error, :bad_params, "invalid parameters for product operation"}
    end
  end

  defp run_product_op(core, gen, op, spec, values) do
    parent = self()

    {pid, ref} =
      spawn_monitor(fn ->
        result =
          if ProductExtensions.current?(core, gen) do
            spec.module.run(op, values, %{core: core}, spec.opts)
          else
            {:error, "unavailable", "product reloaded or entered safe mode"}
          end

        send(parent, {:product_op_result, self(), result})
      end)

    # Guardian ensures the worker is killed on spec.deadline OR if the handler process terminates.
    guardian = spawn_op_guardian(parent, pid, spec.deadline)

    try do
      receive do
        {:product_op_result, ^pid, result} ->
          Process.demonitor(ref, [:flush])
          normalize_op_result(result)

        {:DOWN, ^ref, :process, ^pid, _reason} ->
          {:error, :failed, "product operation #{op} crashed"}
      after
        spec.deadline ->
          Process.exit(pid, :kill)
          Process.demonitor(ref, [:flush])
          {:error, :failed, "product operation #{op} timed out"}
      end
    after
      send(guardian, :done)
    end
  end

  defp spawn_op_guardian(parent, worker, deadline_ms) do
    spawn(fn ->
      parent_ref = Process.monitor(parent)
      worker_ref = Process.monitor(worker)

      receive do
        :done ->
          :ok

        {:DOWN, ^worker_ref, :process, ^worker, _} ->
          :ok

        {:DOWN, ^parent_ref, :process, ^parent, _} ->
          Process.exit(worker, :kill)
      after
        deadline_ms ->
          Process.exit(worker, :kill)
      end
    end)
  end

  defp normalize_op_result(:ok), do: {:ok, %{}}

  defp normalize_op_result({:ok, map}) when is_map(map) do
    _ = JSON.encode!(map)
    {:ok, map}
  rescue
    _ -> {:error, :failed, "product operation returned non-JSON result"}
  end

  defp normalize_op_result(:bad_params), do: {:error, :bad_params, "invalid parameters"}

  defp normalize_op_result({:error, _code, text}) when is_binary(text) do
    {:error, :failed, if(String.valid?(text), do: text, else: String.replace_invalid(text))}
  end

  defp normalize_op_result({:error, code}) when is_atom(code),
    do: {:error, :failed, Atom.to_string(code)}

  defp normalize_op_result(_other),
    do: {:error, :failed, "product operation returned invalid result"}

  defp format_param_specs(params) do
    Map.new(params, fn {name, {need, kind}} ->
      type = if is_atom(kind), do: Atom.to_string(kind), else: "custom"
      {name, %{"required" => need == :required, "type" => type}}
    end)
  end

  defp supervisor_and_config(core) do
    env = Helyx.PluginConfig.get(core, :product_tool)

    with true <- Keyword.keyword?(env),
         sup when not is_nil(sup) <- Keyword.get(env, :supervisor) do
      {:ok, sup, env}
    else
      _other -> {:error, "product tool is not configured"}
    end
  rescue
    ArgumentError -> {:error, "product tool is not configured"}
  end

  defp call_supervisor(fun) do
    {:ok, fun.()}
  catch
    :exit, {:noproc, _} -> {:error, "product supervisor is not running"}
    :exit, {:timeout, _} -> {:error, "product supervisor timed out"}
    :exit, reason -> {:error, "product supervisor unavailable: #{inspect(reason)}"}
  end

  defp runtime_versions(app) do
    base = %{
      "helyx" => app_vsn(:helyx),
      "helyx_plugins" => app_vsn(:helyx_plugins)
    }

    if is_atom(app) and not is_nil(app) do
      Map.put(base, "app", app_vsn(app))
    else
      base
    end
  end

  defp app_vsn(app) do
    case Application.spec(app, :vsn) do
      vsn when is_list(vsn) -> List.to_string(vsn)
      _ -> "unknown"
    end
  end

  defp format_optional_error(nil), do: nil
  defp format_optional_error(err), do: ProductSupervisor.format_error(err)
end
