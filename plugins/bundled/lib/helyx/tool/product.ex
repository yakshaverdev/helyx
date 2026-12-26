defmodule Helyx.Tool.Product do
  @moduledoc """
  Product lifecycle tool connecting the embedded agent to
  `Helyx.ProductSupervisor` (#1169).

  Reads its configuration from Core's `plugin_config:` key `:product_tool`
  (falling back to `Application.get_env(:helyx_plugins, :product_tool)`):

    * `:supervisor` - GenServer name or pid of `Helyx.ProductSupervisor`

  Actions:

    * `"status"` - returns `ProductSupervisor.status/1` as JSON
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

  @impl true
  def name, do: "product"

  @impl true
  def description do
    ~s|Manage the running product lifecycle: inspect status ("status"), | <>
      ~s|compile and atomically reload product code/plugins/children ("reload"), | <>
      ~s|enter safe mode ("enter_safe_mode"), or restart in full mode ("restart_full").|
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "action" => %{
          "type" => "string",
          "enum" => ["status", "reload", "enter_safe_mode", "restart_full"],
          "description" => "Product lifecycle action to perform"
        }
      },
      "required" => ["action"],
      "additionalProperties" => false
    }
  end

  @impl true
  def run(args, _cwd) do
    with {:ok, args} <- Args.check(args, parameters()),
         {:ok, sup} <- supervisor() do
      dispatch(args["action"], sup)
    end
  end

  defp dispatch("status", sup) do
    with {:ok, status} <- call_supervisor(fn -> ProductSupervisor.status(sup) end) do
      payload = %{
        "mode" => Atom.to_string(status.mode),
        "running" => status.running,
        "children" => Enum.map(status.children, &inspect/1),
        "plugins" => Enum.map(status.plugins, &inspect/1),
        "last_error" => format_optional_error(status.last_error)
      }

      {:ok, JSON.encode!(payload)}
    end
  end

  defp dispatch("reload", sup) do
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

  defp dispatch("enter_safe_mode", sup) do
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

  defp dispatch("restart_full", sup) do
    with {:ok, result} <- call_supervisor(fn -> ProductSupervisor.restart_full(sup) end) do
      case result do
        :ok ->
          {:ok, "Restarted in full mode."}

        {:error, reason} ->
          {:error, "restart_full failed: #{ProductSupervisor.format_error(reason)}"}
      end
    end
  end

  defp supervisor do
    env = Helyx.PluginConfig.get(Helyx.PluginConfig.current_core(), :product_tool)

    with true <- Keyword.keyword?(env),
         sup when not is_nil(sup) <- Keyword.get(env, :supervisor) do
      {:ok, sup}
    else
      _other -> {:error, "product tool is not configured"}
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
