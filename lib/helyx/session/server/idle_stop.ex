defmodule Helyx.Session.Server.IdleStop do
  @moduledoc false

  alias Helyx.Session.{Queue, Runs}
  alias Helyx.Session.Server.{Asks, Flow, State}

  # :erlang.start_timer/3 limit; validated at Core startup.
  @max_ms 4_294_967_295
  def max_ms, do: @max_ms

  @spec arm(State.t()) :: State.t()
  def arm(%State{idle_stop: ref} = state) do
    if ref, do: :erlang.cancel_timer(ref)

    case state.deadline_ms.idle_stop do
      nil ->
        %{state | idle_stop: nil}

      ms ->
        if quiet?(state),
          do: %{state | idle_stop: :erlang.start_timer(ms, self(), :idle_stop)},
          else: %{state | idle_stop: nil}
    end
  end

  @spec fired(State.t()) :: {:stop, {:shutdown, :idle}, State.t()} | {:noreply, State.t()}
  def fired(%State{} = state) do
    if quiet?(state) do
      {:stop, {:shutdown, :idle}, %{state | idle_stop: nil}}
    else
      {:noreply, %{state | idle_stop: nil}}
    end
  end

  @spec quiet?(State.t()) :: boolean()
  def quiet?(
        %State{phase: %Flow.Idle{}, subscribers: subscribers, save: save, runs: %Runs{} = runs} =
          state
      )
      when map_size(subscribers) == 0 do
    Queue.empty?(state.queue) and Asks.snapshot(state) == [] and
      match?({:saving, _}, save) and Runs.live_runs(runs) == 0 and not Runs.has_releases?(runs)
  end

  def quiet?(
        %State{
          phase: %Flow.Suspended{
            suspension: %{turn_id: turn_id, items: items},
            turn: %{tool_queue: %{running: running, waiting: waiting}}
          },
          subscribers: subscribers,
          save: {:saving, _},
          runs: %Runs{} = runs
        } = state
      )
      when map_size(subscribers) == 0 and map_size(running) == 0 and waiting == [] do
    Queue.empty?(state.queue) and Runs.live_runs(runs) == 0 and not Runs.has_releases?(runs) and
      not Runs.has_turn_tasks?(runs, turn_id) and
      Enum.all?(items, &(&1.stage == :waiting))
  end

  def quiet?(_state), do: false
end
