defmodule Helyx.Changes.Extension do
  @moduledoc """
  WebSocket extension (`"changes"`) exposing `changes.wait` for payload-free,
  revision-based change notifications.

  Auto-registered by `Helyx.Transport.WebSocket` whenever `:product_tool` is
  configured on `:core`, or register explicitly via `extensions: [Helyx.Changes.Extension]`.
  """

  @behaviour Helyx.Transport.WebSocket.Extension

  alias Helyx.Changes

  # Keep wire deadline safely above max_wait_ms (50_000 ms) so clean timeouts
  # return `{boot, revs, changed: false}` instead of a wire `timeout` error.
  @deadline_ms 60_000
  @max_cursor_topics 128

  @impl true
  def id, do: "changes"

  @impl true
  def ops(_opts) do
    %{
      "changes.wait" => %{
        access: :credential,
        slot?: false,
        deadline: @deadline_ms,
        params: %{
          "after" => {:optional, &cast_cursor/1},
          "wait_ms" => {:optional, &cast_wait_ms/1}
        }
      }
    }
  end

  @impl true
  def run("changes.wait", params, %{core: core}, opts) do
    cursor = Map.get(params, "after")

    wait_opts =
      opts
      |> Keyword.take([:coalesce_ms])
      |> maybe_put(:wait_ms, Map.get(params, "wait_ms"))

    result = Changes.wait(core, cursor, wait_opts)

    {:ok,
     %{
       "boot" => result.boot,
       "revs" => result.revs,
       "changed" => result.changed
     }}
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp cast_wait_ms(ms) when is_integer(ms) and ms >= 1 and ms <= 50_000, do: {:ok, ms}
  defp cast_wait_ms(_other), do: :error

  defp cast_cursor(%{"boot" => boot, "revs" => revs} = map)
       when map_size(map) == 2 and is_binary(boot) and byte_size(boot) <= 64 and
              is_map(revs) and map_size(revs) <= @max_cursor_topics do
    if Enum.all?(revs, fn {k, v} ->
         Changes.valid_topic?(k) and is_integer(v) and v >= 0
       end) do
      {:ok, %{boot: boot, revs: revs}}
    else
      :error
    end
  end

  defp cast_cursor(_other), do: :error
end
