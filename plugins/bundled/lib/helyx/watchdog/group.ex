defmodule Helyx.Watchdog.Group do
  @moduledoc false
  # Releases command PGIDs before watchdogs so watchdogs can reap children;
  # `:atomics` gone-flags prevent signaling recycled PGIDs.

  @wait_ms 5_000
  @initial_poll_ms 25
  @max_poll_ms 100

  @doc false
  def record, do: :atomics.new(1, signed: false)

  @doc false
  def max_cancel_ms, do: Helyx.Watchdog.grace_ms() + 3 * @wait_ms

  @doc false
  def release(handles, mode, deadline, opts \\ []) do
    kill = until_deadline(deadline, Keyword.get(opts, :kill, &kill_cmd/1))
    grace = Keyword.get(opts, :grace_ms, Helyx.Watchdog.grace_ms())

    # Guard against `kill -- -1`, which would signal every process the user can signal.
    groups =
      for {kind, group, record} = handle <- handles,
          kind in [:command, :watchdog] and is_integer(group) and group > 1 and
            is_reference(record),
          do: handle

    live =
      groups
      |> Enum.uniq_by(&elem(&1, 2))
      |> Enum.reject(&confirmed_gone?(elem(&1, 2)))

    commands = for {:command, _group, _record} = handle <- live, do: handle
    watchdogs = for {:watchdog, _group, _record} = handle <- live, do: handle

    # Probe first so already-gone groups do not wait behind a stuck group.
    commands = alive(commands, kill)
    watchdogs = alive(watchdogs, kill)

    left = if mode == :cancel, do: term(commands, within(deadline, grace), kill), else: commands
    _ = kill_and_wait(left, deadline, kill)
    _ = sweep_watchdogs(watchdogs, deadline, kill)

    Enum.reject(groups, &confirmed_gone?(elem(&1, 2)))
  end

  defp term(commands, until, kill) do
    signal(commands, "TERM", kill)
    poll_gone(commands, until, kill, @initial_poll_ms)
  end

  defp sweep_watchdogs(watchdogs, deadline, kill) do
    waiting = poll_gone(watchdogs, within(deadline, @wait_ms), kill, @initial_poll_ms)
    kill_and_wait(waiting, deadline, kill)
  end

  defp kill_and_wait(groups, deadline, kill) do
    signal(groups, "KILL", kill)
    poll_gone(groups, within(deadline, @wait_ms), kill, @initial_poll_ms)
  end

  defp within(deadline, ms), do: min(System.monotonic_time(:millisecond) + ms, deadline)

  defp signal([], _name, _kill), do: :ok

  defp signal(handles, name, kill) do
    kill.(["-#{name}", "--" | Enum.map(handles, &"-#{elem(&1, 1)}")])
    :ok
  end

  defp poll_gone(groups, until, kill, interval) do
    case alive(groups, kill) do
      [] ->
        []

      alive ->
        left_ms = until - System.monotonic_time(:millisecond)

        if left_ms <= 0 do
          alive
        else
          Process.sleep(min(interval, left_ms))
          poll_gone(alive, until, kill, min(interval * 2, @max_poll_ms))
        end
    end
  end

  defp alive(handles, kill) do
    Enum.reject(handles, fn {_kind, group, record} ->
      confirmed_gone?(record) or
        (esrch?(kill.(["-0", "--", "-#{group}"])) and mark_gone(record) == :ok)
    end)
  end

  defp confirmed_gone?(record), do: :atomics.get(record, 1) == 1
  defp mark_gone(record), do: :atomics.put(record, 1, 1)

  defp esrch?({text, status}) when status != 0, do: String.contains?(text, "No such process")
  defp esrch?(_alive_or_skipped), do: false

  defp until_deadline(deadline, kill) do
    fn args ->
      if System.monotonic_time(:millisecond) < deadline, do: kill.(args), else: :skipped
    end
  end

  # Force C locale so `kill(1)` error strings match `"No such process"`.
  defp kill_cmd(args),
    do: System.cmd("kill", args, stderr_to_stdout: true, env: [{"LC_ALL", "C"}])
end
