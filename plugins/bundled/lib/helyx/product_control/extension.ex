defmodule Helyx.ProductControl.Extension do
  @moduledoc """
  WebSocket wire extension (`"product_control"`) exposing `product.*` control
  operations to Desktop, Mobile, and CLI wire clients over protocol 1.
  """

  @behaviour Helyx.Transport.WebSocket.Extension

  alias Helyx.ProductControl

  @impl true
  def id, do: "product_control"

  @impl true
  def ops(_opts) do
    %{
      "product.status" => %{params: %{}, access: :operator, deadline: 10_000},
      "product.ui" => %{
        params: %{"have" => {:optional, :string}},
        access: :credential,
        deadline: 15_000
      },
      "product.guide" => %{
        params: %{"topic" => {:required, :string}},
        access: :operator,
        deadline: 5_000
      },
      "product.reload" => %{
        params: %{"scope" => {:optional, :string}},
        access: :operator,
        deadline: 180_000
      },
      "product.enter_safe_mode" => %{params: %{}, access: :operator, deadline: 180_000},
      "product.restart_full" => %{params: %{}, access: :operator, deadline: 180_000}
    }
  end

  @impl true
  def run("product.status", _params, %{core: core}, _opts),
    do: map_result(ProductControl.status(core))

  def run("product.ui", params, %{core: core}, _opts),
    do: map_result(ProductControl.ui(core, Map.get(params, "have")))

  def run("product.guide", %{"topic" => topic}, _env, _opts) do
    case ProductControl.read_guide(topic) do
      {:ok, content} -> {:ok, %{"topic" => topic, "content" => content}}
      {:error, reason} -> {:error, "bad_params", reason}
    end
  end

  def run("product.reload", params, %{core: core}, _opts) do
    case Map.get(params, "scope") do
      nil ->
        map_result(ProductControl.reload(core))

      scope when scope in ["all", "server", "ui"] ->
        map_result(ProductControl.reload(core, scope: scope))

      other ->
        {:error, "bad_params",
         "invalid reload scope #{inspect(other)}; expected one of: all, server, ui"}
    end
  end

  def run("product.enter_safe_mode", _params, %{core: core}, _opts),
    do: map_result(ProductControl.enter_safe_mode(core))

  def run("product.restart_full", _params, %{core: core}, _opts),
    do: map_result(ProductControl.restart_full(core))

  defp map_result({:ok, result}), do: {:ok, result}
  defp map_result({:error, reason}), do: {:error, "failed", reason}
end
