defmodule Helyx.HarnessIO.CapReplayTest do
  use ExUnit.Case, async: true

  alias Helyx.HarnessIO

  # `@replay_max_bytes` in `Helyx.HarnessIO`.
  @replay_max_bytes 400_000

  test "a history much larger than the cap encodes only the groups it keeps" do
    group_bytes = 1_000
    fits = div(@replay_max_bytes, group_bytes)
    count = fits * 10
    entries = for i <- 1..count, do: {i, 1, true}
    me = self()

    {:ok, kept, cut} =
      HarnessIO.cap_replay(entries, count, fn i ->
        send(me, {:encoded, i})
        :binary.copy("x", group_bytes)
      end)

    assert length(kept) == fits
    assert cut == count - fits

    # The newest `fits` groups, each once, and the one group that passes the cap.
    assert drain([]) == Enum.to_list((count - fits)..count)
  end

  test "preserves the open turn up to the cap and errors when it exceeds it" do
    closed_and_open = [
      {:old_user, 100_000, true},
      {:old_message, 49_000, true},
      {:old_result, 50_000, false},
      {:open_call, 300_000, true},
      {:interrupted, 200, false}
    ]

    kept_open = {:ok, [:old_message, :old_result, :open_call, :interrupted], 1}
    at_cap = [{:open_call, @replay_max_bytes - 200, true}, {:interrupted, 200, false}]
    over_cap = [{:call, 350_000, true}, {:interrupted, 100_000, false}]

    for {label, items, expected} <- [
          {"cuts closed history", closed_and_open, kept_open},
          {"keeps open turn at cap", at_cap, {:ok, [:open_call, :interrupted], 0}},
          {"errors over cap", over_cap, {:error, {:replay_over_limit, 450_000}}}
        ] do
      assert run_cap(items) == expected, label
    end
  end

  defp run_cap(items) do
    entries = for {group, _size, start?} <- items, do: {group, 1, start?}
    sizes = Map.new(items, fn {group, size, _start?} -> {group, size} end)
    encode = fn group -> :binary.copy("x", Map.fetch!(sizes, group)) end

    case HarnessIO.cap_replay(entries, length(entries), encode) do
      {:ok, kept, cut} -> {:ok, Enum.map(kept, fn {group, _data} -> group end), cut}
      error -> error
    end
  end

  defp drain(acc) do
    receive do
      {:encoded, i} -> drain([i | acc])
    after
      0 -> acc
    end
  end
end
