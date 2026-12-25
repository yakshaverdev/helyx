defmodule Helyx.Hub.Access.Subscriptions do
  @moduledoc false

  alias Helyx.Hub
  alias Helyx.Hub.{Access, Subscriptions, Webhook}

  def create(config, {id, fields}, until \\ :infinity) do
    case Subscriptions.create(config, id, fields, until) do
      {:ok, row} ->
        {:ok,
         %{"subscription" => wire(row), "secret" => row.secret, "path" => Subscriptions.path(row)}}

      other ->
        Access.error(other)
    end
  end

  def list(config, id) do
    case Subscriptions.list(config, id) do
      {:ok, rows} -> {:ok, %{"subscriptions" => Enum.map(rows, &wire/1)}}
      other -> Access.error(other)
    end
  end

  # Runs HMAC verification, payload rendering, and delivery insert in the caller process.
  def webhook(arg, id, %{headers: headers, body: body}) do
    if String.valid?(body) do
      signature = signature(headers)

      try do
        config = Hub.config!(arg.hub)
        Webhook.accept(id, signature, body, Hub.deadline(), config.db)
      catch
        :exit, _reason -> {:ok, 503, ""}
      end
    else
      {:ok, 400, ""}
    end
  end

  defp signature(headers) do
    case for {"x-hub-signature-256", value} <- headers, do: value do
      [value | _] -> value
      [] -> nil
    end
  end

  defp wire(row),
    do: row |> Subscriptions.view() |> Access.wire() |> Map.put("path", Subscriptions.path(row))
end
