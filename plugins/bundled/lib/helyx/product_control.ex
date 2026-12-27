defmodule Helyx.ProductControl do
  @moduledoc """
  Shared server-side control plane over `Helyx.ProductSupervisor` and packaged
  versioned Helyx guides.

  Used by `Helyx.Tool.Product` (in-session LLM calls), `Helyx.ProductControl.Extension`
  (`product.*` WebSocket wire ops), and `Helyx.ProductControl.Plug` (loopback
  `POST /control` for `helyx status`, `helyx reload`, and `helyx mcp`).
  """

  alias Helyx.ProductSupervisor

  @guide_files %{
    "extend" => "extend.md",
    "ui_screens" => "ui_screens.md",
    "reload_and_safety" => "reload_and_safety.md"
  }

  @guide_topics ["extend", "ui_screens", "reload_and_safety"]

  @doc "Returns the supported versioned guide topic names."
  @spec guide_topics() :: [String.t()]
  def guide_topics, do: @guide_topics

  @doc "Returns true when `core` has a `:product_tool` supervisor configured."
  @spec configured?(Helyx.Core.name() | nil) :: boolean()
  def configured?(core) do
    case supervisor_and_config(core) do
      {:ok, _sup, _cfg} -> true
      {:error, _} -> false
    end
  end

  @doc "Reads a packaged versioned Helyx guide by topic name."
  @spec read_guide(term()) :: {:ok, String.t()} | {:error, String.t()}
  def read_guide(topic) when is_binary(topic) do
    case Map.fetch(@guide_files, topic) do
      {:ok, filename} ->
        path = Path.join([Application.app_dir(:helyx_plugins, "priv/guides"), filename])

        case File.read(path) do
          {:ok, content} -> {:ok, content}
          {:error, reason} -> {:error, "could not read guide #{topic}: #{inspect(reason)}"}
        end

      :error ->
        {:error,
         "unknown guide topic #{inspect(topic)}; expected one of: #{Enum.join(@guide_topics, ", ")}"}
    end
  end

  def read_guide(_other) do
    {:error,
     ~s|missing required "topic" for action "guide"; expected one of: #{Enum.join(@guide_topics, ", ")}|}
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
         "versions" => runtime_versions(app),
         "children" => Enum.map(status.children, &inspect/1),
         "plugins" => Enum.map(status.plugins, &inspect/1),
         "wire_extensions" => Enum.map(status.wire_extensions, &inspect/1),
         "last_error" => format_optional_error(status.last_error)
       }}
    end
  end

  @doc "Compiles the product project and atomically reloads changed modules, plugins, and children."
  @spec reload(Helyx.Core.name() | nil) :: {:ok, map()} | {:error, String.t()}
  def reload(core) do
    with {:ok, sup, _cfg} <- supervisor_and_config(core),
         {:ok, result} <- call_supervisor(fn -> ProductSupervisor.reload(sup) end) do
      case result do
        {:ok, %{loaded: loaded, unloaded: unloaded, plugins: plugins}} ->
          {:ok,
           %{
             "loaded" => Enum.map(loaded, &inspect/1),
             "unloaded" => Enum.map(unloaded, &inspect/1),
             "plugins" => Enum.map(plugins, &inspect/1)
           }}

        {:error, reason} ->
          {:error, "reload failed: #{ProductSupervisor.format_error(reason)}"}
      end
    end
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

  @doc ~s|Dispatches a structured control request map ("action", optional "topic").|
  @spec dispatch(Helyx.Core.name() | nil, map()) ::
          {:ok, map()} | {:error, :bad_params | :failed, String.t()}
  def dispatch(_core, %{"action" => "guide"} = params) do
    topic = Map.get(params, "topic")

    case read_guide(topic) do
      {:ok, content} -> {:ok, %{"topic" => topic, "content" => content}}
      {:error, reason} -> {:error, :bad_params, reason}
    end
  end

  def dispatch(core, %{"action" => "status"}), do: wrap_failed(status(core))
  def dispatch(core, %{"action" => "reload"}), do: wrap_failed(reload(core))
  def dispatch(core, %{"action" => "enter_safe_mode"}), do: wrap_failed(enter_safe_mode(core))
  def dispatch(core, %{"action" => "restart_full"}), do: wrap_failed(restart_full(core))

  def dispatch(_core, %{"action" => action}) do
    {:error, :bad_params,
     "unknown action #{inspect(action)}; expected one of: status, guide, reload, enter_safe_mode, restart_full"}
  end

  def dispatch(_core, _params), do: {:error, :bad_params, ~s|missing required "action"|}

  defp wrap_failed({:ok, result}), do: {:ok, result}
  defp wrap_failed({:error, reason}), do: {:error, :failed, reason}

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
