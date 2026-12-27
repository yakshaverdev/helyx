defmodule Helyx.Changes do
  @moduledoc """
  Payload-free, coalescing change notifications scoped per `Helyx.Core`.

  Publishers call `touch(core, topic)` with a static, dotted topic name
  (such as `"helyx.product"` or `"app.people"`, never dynamic IDs or secrets).
  Consumers call `wait/3` (or the `changes.wait` WebSocket op) with their last
  `%{boot, revs}` cursor and re-fetch authoritative state through normal
  authorized operations whenever a topic's revision advances or `boot` changes.
  """

  alias Helyx.Changes.Store

  @topic_rule ~r/\A[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)+\z/
  @max_topic_bytes 64
  @default_wait_ms 25_000
  @max_wait_ms 50_000
  @default_coalesce_ms 150

  @type cursor :: %{boot: String.t(), revs: %{String.t() => non_neg_integer()}}
  @type wait_result :: %{
          boot: String.t(),
          revs: %{String.t() => non_neg_integer()},
          changed: boolean()
        }

  @doc "Returns the maximum wait duration accepted by `wait/3` and `changes.wait`."
  @spec max_wait_ms() :: pos_integer()
  def max_wait_ms, do: @max_wait_ms

  @doc "Returns true when `topic` is a valid static dotted topic name (1..64 bytes)."
  @spec valid_topic?(term()) :: boolean()
  def valid_topic?(topic) when is_binary(topic) do
    byte_size(topic) <= @max_topic_bytes and Regex.match?(@topic_rule, topic)
  end

  def valid_topic?(_other), do: false

  @doc """
  Bumps the monotonic revision counter for `{core, topic}` and wakes waiters.
  """
  @spec touch(Helyx.Core.name(), String.t()) :: :ok | {:error, :invalid_topic | :too_many_topics}
  def touch(core, topic) when is_atom(core) and core != nil do
    if valid_topic?(topic) do
      bump(core, topic)
    else
      {:error, :invalid_topic}
    end
  end

  def touch(_core, _topic), do: {:error, :invalid_topic}

  @doc "Returns the current `%{boot, revs}` revision snapshot for `core`."
  @spec snapshot(Helyx.Core.name()) :: cursor()
  def snapshot(core) when is_atom(core) and core != nil do
    revs =
      Store.table()
      |> :ets.match({{:topic, core, :"$1"}, :"$2"})
      |> Map.new(fn [topic, rev] -> {topic, rev} end)

    %{boot: Store.boot(), revs: revs}
  rescue
    ArgumentError -> %{boot: "", revs: %{}}
  end

  @doc """
  Waits until `core`'s revision snapshot differs from `cursor` (or `timeout_ms` elapses).

  Registers in `Helyx.Changes.Registry` BEFORE reading the snapshot so no
  change between read and wait can be missed. Coalesces rapid bursts for
  `:coalesce_ms` (default #{@default_coalesce_ms} ms) after the first signal.
  """
  @spec wait(Helyx.Core.name(), cursor() | nil, keyword()) :: wait_result()
  def wait(core, cursor \\ nil, opts \\ []) when is_atom(core) and core != nil do
    wait_ms =
      opts
      |> Keyword.get(:wait_ms, @default_wait_ms)
      |> max(1)
      |> min(@max_wait_ms)

    coalesce_ms =
      opts
      |> Keyword.get(:coalesce_ms, @default_coalesce_ms)
      |> max(0)

    {:ok, _owner} = Registry.register(Helyx.Changes.Registry, core, :waiter)

    try do
      snap = snapshot(core)

      if changed?(cursor, snap) do
        Map.put(snap, :changed, true)
      else
        await_change(core, cursor, wait_ms, coalesce_ms)
      end
    after
      Registry.unregister(Helyx.Changes.Registry, core)
    end
  end

  @doc false
  @spec clear(Helyx.Core.name()) :: :ok
  def clear(core) when is_atom(core) and core != nil do
    Store.clear(core)
    dispatch(core)
  end

  defp bump(core, topic) do
    table = Store.table()
    key = {:topic, core, topic}

    result =
      try do
        :ets.update_counter(table, key, 1)
        :ok
      rescue
        ArgumentError -> Store.register_and_bump(core, topic)
      end

    if result == :ok, do: dispatch(core)
    result
  catch
    :exit, _reason -> :ok
  end

  defp dispatch(core) do
    Registry.dispatch(Helyx.Changes.Registry, core, fn entries ->
      for {pid, _} <- entries, do: send(pid, :helyx_changed)
    end)

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp changed?(nil, _snap), do: true
  defp changed?(%{boot: boot, revs: revs}, %{boot: boot, revs: revs}), do: false
  defp changed?(_cursor, _snap), do: true

  defp await_change(core, cursor, wait_ms, coalesce_ms) do
    deadline = System.monotonic_time(:millisecond) + wait_ms
    wait_loop(core, cursor, deadline, coalesce_ms)
  end

  defp wait_loop(core, cursor, deadline, coalesce_ms) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      :helyx_changed ->
        left = max(deadline - System.monotonic_time(:millisecond), 0)
        drain_coalesce(min(coalesce_ms, left))
        snap = snapshot(core)

        if changed?(cursor, snap) or System.monotonic_time(:millisecond) >= deadline do
          Map.put(snap, :changed, changed?(cursor, snap))
        else
          wait_loop(core, cursor, deadline, coalesce_ms)
        end
    after
      remaining ->
        snap = snapshot(core)
        Map.put(snap, :changed, changed?(cursor, snap))
    end
  end

  defp drain_coalesce(0), do: flush_signals()

  defp drain_coalesce(ms) do
    until = System.monotonic_time(:millisecond) + ms
    drain_until(until)
  end

  defp drain_until(until) do
    left = until - System.monotonic_time(:millisecond)

    if left <= 0 do
      flush_signals()
    else
      receive do
        :helyx_changed -> drain_until(until)
      after
        left -> :ok
      end
    end
  end

  defp flush_signals do
    receive do
      :helyx_changed -> flush_signals()
    after
      0 -> :ok
    end
  end
end
