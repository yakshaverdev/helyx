defmodule Helyx.Tool.Product do
  @moduledoc """
  Product lifecycle and self-guidance tool connecting the embedded agent to
  `Helyx.ProductControl` and versioned Helyx guides.

  Reads its configuration from Core's `plugin_config:` key `:product_tool`
  (falling back to `Application.get_env(:helyx_plugins, :product_tool)`):

    * `:supervisor` - GenServer name or pid of `Helyx.ProductSupervisor`
    * `:app` - optional OTP application atom of the running product
    * `:name` - optional human-readable display name of the running product
    * `:source_dir` - optional path to the product source checkout
  """

  @behaviour Helyx.Tool

  alias Helyx.ProductControl
  alias Helyx.Tool.Args

  @doc "Returns the supported guide topic names."
  @spec guide_topics() :: [String.t()]
  defdelegate guide_topics, to: ProductControl

  @doc "Reads a packaged versioned Helyx guide by topic name."
  @spec read_guide(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  defdelegate read_guide(topic), to: ProductControl

  @impl true
  def name, do: "product"

  @impl true
  def description do
    ~s|Inspect, learn, and manage the running Helyx product: | <>
      ~s|read versioned Helyx guides or live BEAM module APIs BEFORE editing product code ("guide" with topic: "extend", "ui_screens", "reload_and_safety", or an allowlisted Helyx.* module), | <>
      ~s|inspect live status, plugins, UI bundle status, reload capability, and versions ("status"), | <>
      ~s|compile and atomically reload Elixir product code and/or Desktop UI bundles ("reload", optional scope: "all", "server", or "ui"), | <>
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
          "enum" => ProductControl.valid_guide_targets(),
          "description" =>
            "Guide topic or allowlisted Helyx API module (required when action is \"guide\")"
        },
        "scope" => %{
          "type" => "string",
          "enum" => ["all", "server", "ui"],
          "description" => "Reload scope (optional when action is \"reload\"; default \"all\")"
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

  defp dispatch_action(%{"action" => "guide"} = args),
    do: ProductControl.read_guide(args["topic"])

  defp dispatch_action(%{"action" => "status"}) do
    with {:ok, payload} <- ProductControl.status(Helyx.PluginConfig.current_core()) do
      {:ok, JSON.encode!(payload)}
    end
  end

  defp dispatch_action(%{"action" => "reload"} = args) do
    opts =
      case Map.get(args, "scope") do
        nil -> []
        scope -> [scope: scope]
      end

    with {:ok, payload} <- ProductControl.reload(Helyx.PluginConfig.current_core(), opts) do
      {:ok, JSON.encode!(payload)}
    end
  end

  defp dispatch_action(%{"action" => "enter_safe_mode"}) do
    with {:ok, %{"message" => msg}} <-
           ProductControl.enter_safe_mode(Helyx.PluginConfig.current_core()) do
      {:ok, msg}
    end
  end

  defp dispatch_action(%{"action" => "restart_full"}) do
    with {:ok, %{"message" => msg}} <-
           ProductControl.restart_full(Helyx.PluginConfig.current_core()) do
      {:ok, msg}
    end
  end
end
