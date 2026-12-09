defmodule Helyx.Session.Hands.End do
  @moduledoc false

  alias Helyx.Session.Background
  alias Helyx.Session.Hands.{Entry, Hooks, Outcome, Release, Sources, State}

  def deliver(ref, result, state) do
    %Entry{kind: kind} = entry = Map.fetch!(state.tasks, ref)

    case kind do
      {:hook, _chain_id, _run} -> Hooks.deliver(state, ref, result)
      {:source, _plugin} -> Sources.deliver(state, ref)
      {:server, _source, _launch} -> Sources.deliver(state, ref)
      _kind -> answered(state, ref, entry, result)
    end
  end

  @doc false
  def finish(state, refs, mode, ms, kill?) do
    {gone, tasks} = Map.split(state.tasks, refs)

    if kill?,
      do: Enum.each(gone, fn {_ref, entry} -> Task.shutdown(entry.task, :brutal_kill) end)

    by_tool =
      Enum.reduce(gone, %{}, fn {_ref, entry}, acc ->
        Release.add(acc, %{entry.tool => entry.handles})
      end)

    left = Release.run(by_tool, mode, ms, state.core)
    held = state.unconfirmed ++ Enum.concat(Map.values(left))
    {left, %{state | tasks: tasks, unconfirmed: held}}
  end

  # Kill orphan hook Tasks and release handles before sending outcome to session.
  defp answered(state, ref, entry, result) do
    state = orphans(state, entry)
    {left, state} = finish(state, [ref], :deliver, state.release_ms, false)
    send(state.session, Outcome.of(entry, Release.error(left) || result))
    ended(state, entry.kind)
  end

  defp orphans(state, %Entry{} = entry) do
    case State.chain(entry) do
      nil -> state
      chain_id -> Hooks.orphans(state, entry.turn_id, chain_id)
    end
  end

  defp ended(state, {:run, id}),
    do: %{state | background: Background.ended(state.background, {:background, id})}

  defp ended(state, _kind), do: state
end
