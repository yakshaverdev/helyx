defmodule Helyx.Session.Server.IdleStop do
  @moduledoc false

  alias Helyx.Session.{Hands, Queue}
  alias Helyx.Session.Server.{Asks, Flow, State}

  @live_runs_ms 1_000
  def live_runs_ms, do: @live_runs_ms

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
        %State{phase: %Flow.Idle{}, subscribers: subscribers, save: save, hands: hands} = state
      )
      when map_size(subscribers) == 0 and is_pid(hands) do
    Queue.empty?(state.queue) and Asks.snapshot(state) == [] and
      match?({:saving, _}, save) and quiet_hands?(hands)
  end

  def quiet?(_state), do: false

  defp quiet_hands?(hands) do
    Hands.live_runs(hands, live_runs_ms()) == 0
  catch
    :exit, _reason -> false
  end
end
