defmodule Helyx.Session.Server.Feed do
  @moduledoc false

  alias Helyx.{Event, ModelRef}
  alias Helyx.Session.Server.{Asks, Flow, State}

  @max_queue 256
  def max_queue, do: @max_queue

  def live(%State{} = state) do
    %Helyx.Sessions.Live{
      id: state.id,
      instance_id: state.instance_id,
      cwd: state.cwd,
      model: ModelRef.to_string(state.model),
      status: if(Flow.idle?(state.phase), do: :idle, else: :running),
      parent: state.parent
    }
  end

  def sync(%State{instance_id: nil} = state), do: state

  def sync(%State{} = state) do
    key = {state.instance_id, Flow.idle?(state.phase), state.model}

    if key == state.fed do
      state
    else
      dispatch(state.core, :live, live(state))
      %{state | fed: key}
    end
  end

  def event(core, %Event{type: type} = event), do: dispatch(core, type, event)

  # Update fed key after sending Sync so the next sync/1 does not emit a duplicate Live.
  def reply(%State{instance_id: nil} = state, _watcher), do: state

  def reply(%State{} = state, watcher) do
    sync = %Helyx.Sessions.Sync{
      live: live(state),
      asks: Enum.map(Asks.snapshot(state), & &1.ask_id)
    }

    registry = Helyx.Core.feed_registry(state.core)

    for {^watcher, dropped} <- Registry.lookup(registry, :live),
        do: deliver(watcher, dropped, {:helyx_feed, self(), sync})

    key = {state.instance_id, Flow.idle?(state.phase), state.model}
    %{state | fed: key}
  end

  defp dispatch(core, key, payload) do
    Registry.dispatch(Helyx.Core.feed_registry(core), key, fn entries ->
      for {pid, dropped} <- entries, do: deliver(pid, dropped, {:helyx_feed, self(), payload})
    end)
  end

  defp deliver(pid, dropped, message) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} when n < @max_queue -> send(pid, message)
      {:message_queue_len, _n} -> :counters.add(dropped, 1, 1)
      nil -> :ok
    end
  end
end
