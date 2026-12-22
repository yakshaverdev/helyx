defmodule Mix.Tasks.Helyx.StatsTest do
  # Not async: sessions_dir is application env.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  defp error(args) do
    stderr =
      capture_io(:stderr, fn ->
        assert catch_exit(Mix.Tasks.Helyx.Stats.run(args)) == {:shutdown, 1}
      end)

    String.trim(stderr)
  end

  @tag :tmp_dir
  test "prints text and JSON reports for the default window", %{tmp_dir: dir} do
    Application.put_env(:coding_agent, :sessions_dir, dir)
    on_exit(fn -> Application.delete_env(:coding_agent, :sessions_dir) end)

    now = DateTime.utc_now()
    ts = now |> DateTime.add(-3_600, :second) |> DateTime.to_iso8601()

    message = %{
      "id" => "m1",
      "type" => "message",
      "role" => "assistant",
      "model" => "m/x",
      "stop_reason" => "end_turn",
      "usage" => %{"input" => 10, "output" => 5, "cache_read" => 0, "cache_write" => 0},
      "content" => [%{"type" => "text", "text" => "hi"}]
    }

    Helyx.Test.SessionFile.with_store(dir, fn store ->
      {:ok, _} = Helyx.Store.create_session(store, "session00001", dir, "m/x")
      :ok = Helyx.Store.append_entry(store, "session00001", "message", message, timestamp: ts)
    end)

    text = capture_io(fn -> Mix.Tasks.Helyx.Stats.run([]) end)
    assert text =~ "Totals" and text =~ "tokens in" and text =~ "10"

    json = capture_io(fn -> Mix.Tasks.Helyx.Stats.run(["--json"]) end)
    assert JSON.decode!(json)["totals"]["input"] == 10
  end

  test "rejects invalid flags, arguments, and date windows" do
    for {argv, expected} <- [
          {["--days", "7", "--since", "2026-01-01"],
           "helyx.stats: use either --days or --since, not both"},
          {["--days", "0"], "helyx.stats: --days must be between 1 and 3650"},
          {["--days", "3651"], "helyx.stats: --days must be between 1 and 3650"},
          {["--since", "nope"], "helyx.stats: invalid date for --since: nope"},
          {["--until", "2026-13-01"], "helyx.stats: invalid date for --until: 2026-13-01"},
          {["--bogus"], "helyx.stats: unknown switch --bogus"},
          {["extra"], "helyx.stats: unexpected argument extra"},
          {["--since", "2026-02-02", "--until", "2026-02-01"],
           "helyx.stats: the window is empty: since must be before until"}
        ],
        do: assert(error(argv) == expected, inspect(argv))
  end
end
