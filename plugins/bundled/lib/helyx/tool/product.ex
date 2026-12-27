defmodule Helyx.Tool.Product do
  @moduledoc """
  Product lifecycle and self-guidance tool connecting the embedded agent to
  `Helyx.ProductSupervisor` (#1169) and versioned Helyx guides (#1009).

  Reads its configuration from Core's `plugin_config:` key `:product_tool`
  (falling back to `Application.get_env(:helyx_plugins, :product_tool)`):

    * `:supervisor` - GenServer name or pid of `Helyx.ProductSupervisor`
    * `:app` - optional OTP application atom of the running product
    * `:name` - optional human-readable display name of the running product
    * `:source_dir` - optional path to the product source checkout

  Actions:

    * `"guide"` - returns a versioned Helyx guide (`"extend"`, `"ui_screens"`,
      or `"reload_and_safety"`) packaged inside `:helyx_plugins`'s `priv/guides/`
    * `"status"` - returns `ProductSupervisor.status/1` plus source/reload
      availability and loaded framework versions as JSON
    * `"reload"` - compiles the product project and atomically reloads changed
      modules, plugins, and children via `ProductSupervisor.reload/1`
    * `"enter_safe_mode"` - stops product children, disables product plugins,
      and persists safe mode via `ProductSupervisor.enter_safe_mode/1`
    * `"restart_full"` - restarts product children and re-enables product
      plugins via `ProductSupervisor.restart_full/1`
  """

  @behaviour Helyx.Tool

  alias Helyx.ProductSupervisor
  alias Helyx.Tool.Args

  @guide_files %{
    "extend" => "extend.md",
    "ui_screens" => "ui_screens.md",
    "reload_and_safety" => "reload_and_safety.md"
  }

  @guide_topics ["extend", "ui_screens", "reload_and_safety"]

  @doc "Returns the supported guide topic names."
  @spec guide_topics() :: [String.t()]
  def guide_topics, do: @guide_topics

  @doc "Reads a packaged versioned Helyx guide by topic name."
  @spec read_guide(String.t()) :: {:ok, String.t()} | {:error, String.t()}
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

  @impl true
  def name, do: "product"

  @impl true
  def description do
    ~s|Inspect, learn, and manage the running Helyx product: | <>
      ~s|read versioned Helyx guides BEFORE editing product code ("guide" with topic: "extend", "ui_screens", or "reload_and_safety"), | <>
      ~s|inspect live status, plugins, reload capability, and versions ("status"), | <>
      ~s|compile and atomically reload Elixir product code/plugins/children ("reload"), | <>
      ~s|enter safe mode ("enter_safe_mode"), or restart in full mode ("restart_full").|
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "action" => %{
          "type" => "string",
          "enum" => ["status", "guide", "reload", "enter_safe_mode", "restart_full"],
          "description" => "Product action to perform"
        },
        "topic" => %{
          "type" => "string",
          "enum" => @guide_topics,
          "description" => "Guide topic (required when action is \"guide\")"
        }
      },
      "required" => ["action"],
      "additionalProperties" => false
    }
  end

  @impl true
  def run(args, _cwd) do
    with {:ok, checked} <- Args.check(args, parameters()) do
      dispatch_action(checked)
    end
  end

  defp dispatch_action(%{"action" => "guide"} = args), do: dispatch_guide(args["topic"])

  defp dispatch_action(%{"action" => action}) do
    with {:ok, sup, cfg} <- supervisor_and_config() do
      dispatch(action, sup, cfg)
    end
  end

  defp dispatch_guide(topic) when is_binary(topic), do: read_guide(topic)

  defp dispatch_guide(_missing) do
    {:error,
     ~s|missing required "topic" for action "guide"; expected one of: #{Enum.join(@guide_topics, ", ")}|}
  end

  defp dispatch("status", sup, cfg) do
    with {:ok, status} <- call_supervisor(fn -> ProductSupervisor.status(sup) end) do
      app = Keyword.get(cfg, :app)
      source_dir = status.project_dir || Keyword.get(cfg, :source_dir)

      payload = %{
        "app" => if(is_atom(app) and not is_nil(app), do: Atom.to_string(app), else: app),
        "mode" => Atom.to_string(status.mode),
        "running" => status.running,
        "source_dir" => source_dir,
        "can_reload" => status.can_reload,
        "versions" => runtime_versions(app),
        "children" => Enum.map(status.children, &inspect/1),
        "plugins" => Enum.map(status.plugins, &inspect/1),
        "last_error" => format_optional_error(status.last_error)
      }

      {:ok, JSON.encode!(payload)}
    end
  end

  defp dispatch("reload", sup, _cfg) do
    with {:ok, result} <- call_supervisor(fn -> ProductSupervisor.reload(sup) end) do
      case result do
        {:ok, %{loaded: loaded, unloaded: unloaded, plugins: plugins}} ->
          {:ok,
           JSON.encode!(%{
             "loaded" => Enum.map(loaded, &inspect/1),
             "unloaded" => Enum.map(unloaded, &inspect/1),
             "plugins" => Enum.map(plugins, &inspect/1)
           })}

        {:error, reason} ->
          {:error, "reload failed: #{ProductSupervisor.format_error(reason)}"}
      end
    end
  end

  defp dispatch("enter_safe_mode", sup, _cfg) do
    with {:ok, result} <- call_supervisor(fn -> ProductSupervisor.enter_safe_mode(sup) end) do
      case result do
        :ok ->
          {:ok, "Entered safe mode."}

        {:error, reason} ->
          {:error,
           "entered safe mode in memory, but failed to persist state: #{ProductSupervisor.format_error(reason)}"}
      end
    end
  end

  defp dispatch("restart_full", sup, _cfg) do
    with {:ok, result} <- call_supervisor(fn -> ProductSupervisor.restart_full(sup) end) do
      case result do
        :ok ->
          {:ok, "Restarted in full mode."}

        {:error, reason} ->
          {:error, "restart_full failed: #{ProductSupervisor.format_error(reason)}"}
      end
    end
  end

  defp supervisor_and_config do
    env = Helyx.PluginConfig.get(Helyx.PluginConfig.current_core(), :product_tool)

    with true <- Keyword.keyword?(env),
         sup when not is_nil(sup) <- Keyword.get(env, :supervisor) do
      {:ok, sup, env}
    else
      _other -> {:error, "product tool is not configured"}
    end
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

  defp call_supervisor(fun) do
    {:ok, fun.()}
  catch
    :exit, {:noproc, _} -> {:error, "product supervisor is not running"}
    :exit, {:timeout, _} -> {:error, "product supervisor timed out"}
    :exit, reason -> {:error, "product supervisor unavailable: #{inspect(reason)}"}
  end

  defp format_optional_error(nil), do: nil
  defp format_optional_error(err), do: ProductSupervisor.format_error(err)
end
