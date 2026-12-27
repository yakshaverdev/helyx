defmodule Helyx.Changes.Store do
  @moduledoc false

  use GenServer

  @table :helyx_changes
  @max_topics_per_core 128

  @spec table() :: atom()
  def table, do: @table

  @spec max_topics_per_core() :: pos_integer()
  def max_topics_per_core, do: @max_topics_per_core

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  @doc false
  @spec boot() :: String.t()
  def boot do
    case :ets.lookup(@table, :boot) do
      [{:boot, token}] -> token
      _ -> ""
    end
  rescue
    ArgumentError -> ""
  end

  @doc false
  @spec register_and_bump(Helyx.Core.name(), String.t()) :: :ok | {:error, :too_many_topics}
  def register_and_bump(core, topic) do
    GenServer.call(__MODULE__, {:register_and_bump, core, topic})
  end

  @doc false
  @spec clear(Helyx.Core.name()) :: :ok
  def clear(core) do
    GenServer.call(__MODULE__, {:clear, core})
  end

  @impl true
  def init(:ok) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    boot = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    :ets.insert(@table, {:boot, boot})
    wake_all_waiters()
    {:ok, %{boot: boot}}
  end

  @impl true
  def handle_call({:register_and_bump, core, topic}, _from, state) do
    key = {:topic, core, topic}

    case :ets.lookup(@table, key) do
      [{^key, _rev}] ->
        :ets.update_counter(@table, key, 1)
        {:reply, :ok, state}

      [] ->
        count = topic_count(core)

        if count >= @max_topics_per_core do
          {:reply, {:error, :too_many_topics}, state}
        else
          :ets.insert(@table, {key, 1})
          :ets.insert(@table, {{:count, core}, count + 1})
          {:reply, :ok, state}
        end
    end
  end

  def handle_call({:clear, core}, _from, state) do
    :ets.match_delete(@table, {{:topic, core, :_}, :_})
    :ets.delete(@table, {:count, core})
    {:reply, :ok, state}
  end

  defp topic_count(core) do
    case :ets.lookup(@table, {:count, core}) do
      [{_, n}] -> n
      [] -> 0
    end
  end

  # Wake any in-flight waiters if the store restarts so they observe the new boot token.
  defp wake_all_waiters do
    pids = Registry.select(Helyx.Changes.Registry, [{{:_, :"$1", :_}, [], [:"$1"]}])
    for pid <- Enum.uniq(pids), do: send(pid, :helyx_changed)
    :ok
  rescue
    ArgumentError -> :ok
  end
end
