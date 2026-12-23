defmodule CodingAgent.LedgerTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Ledger
  alias Helyx.{Message, Store, Usage}
  alias Helyx.Session.Totals
  alias Helyx.Test.SessionFile

  @moduletag :tmp_dir
  @since ~U[2026-11-01 00:00:00Z]
  @until ~U[2026-11-04 00:00:00Z]

  defp msg(id, ts, role, fields),
    do: {ts, Map.merge(%{"id" => id, "type" => "message", "role" => role}, fields)}

  defp user(id, ts, text, kind \\ "user") do
    origin = %{"kind" => kind, "id" => if(kind == "user", do: nil, else: "x")}
    blocks = [%{"type" => "text", "text" => text}]
    msg(id, ts, "user", %{"origin" => origin, "content" => blocks})
  end

  defp assistant(id, ts, content, usage, opts \\ []) do
    blocks = if is_binary(content), do: [%{"type" => "text", "text" => content}], else: content

    fields = %{
      "model" => Keyword.get(opts, :model, "m/x"),
      "stop_reason" => Keyword.get(opts, :stop, "end_turn"),
      "content" => blocks
    }

    msg(id, ts, "assistant", if(usage, do: Map.put(fields, "usage", usage), else: fields))
  end

  defp assistant_call(id, ts, call_id, name, usage \\ nil) do
    block = %{"type" => "tool_call", "id" => call_id, "name" => name, "arguments" => %{}}
    assistant(id, ts, [block], usage, stop: "tool_use")
  end

  defp tool_result(id, ts, call_id, name, opts \\ []) do
    msg(id, ts, "tool_result", %{
      "tool_call_id" => call_id,
      "tool_name" => name,
      "is_error" => Keyword.get(opts, :error, false),
      "content" => [%{"type" => "text", "text" => "ok"}]
    })
  end

  defp usage(input, output, opts \\ []) do
    %{
      "input" => input,
      "output" => output,
      "cache_read" => opts[:cache_read] || 0,
      "cache_write" => opts[:cache_write] || 0
    }
  end

  defp write(dir, id, cwd, entries, opts \\ []) do
    model = Keyword.get(opts, :model, "m/x")
    parent = opts[:parent] && %{session_id: opts[:parent], call_id: "call_1"}
    now = Keyword.get(opts, :updated_at, DateTime.to_unix(@since) + 3_600)

    SessionFile.with_store(dir, fn store ->
      {:ok, _} = Store.create_session(store, id, cwd, model, parent, now: now)

      for {ts, entry} <- entries do
        :ok = Store.append_entry(store, id, entry["type"], entry, timestamp: ts, now: now)
      end
    end)
  end

  defp read(dir, opts \\ []) do
    {:ok, ledger} = Ledger.read(dir, Keyword.merge([since: @since, until: @until], opts))
    ledger
  end

  defp add_all(specs) do
    Enum.reduce(specs, %Totals{}, fn {input, output, opts}, totals ->
      u = %Usage{
        input: input,
        output: output,
        cache_read: opts[:cache_read] || 0,
        cache_write: opts[:cache_write] || 0
      }

      Totals.add(totals, %Message{role: :assistant, content: [], usage: u})
    end)
  end

  test "folds totals, breakdowns, prompts, parent links, and edge usages", %{tmp_dir: dir} do
    others =
      for {kind, n} <- Enum.with_index(~w(product background hook)) do
        user("u#{n}", "2026-11-01T09:00:0#{n}Z", "from #{kind}", kind)
      end

    u1 = usage(10, 5, cache_read: 2, cache_write: 1)
    u2 = usage(20, 7, cache_read: 3)
    u3 = usage(30, 9, cache_read: 4, cache_write: 2)

    a1 = assistant("m1", "2026-11-01T10:00:00Z", "a", u1, model: "m/a")
    a2 = assistant("m2", "2026-11-02T10:00:00Z", "b", u2, model: "m/b")
    a3 = assistant("m3", "2026-11-03T10:00:00Z", "c", u3, model: "m/a")
    zero = assistant("m4", "2026-11-02T11:00:00Z", "z", usage(0, 0), model: "m/z")
    none = assistant("m5", "2026-11-02T12:00:00Z", "n", nil, model: "m/n")

    typed = user("u9", "2026-11-01T09:00:09Z", "typed")
    write(dir, "session00001", "/repo/a", others ++ [typed, a1, a3], model: "m/a")
    write(dir, "session00002", "/repo/b", [a2], model: "m/b", parent: "parent000001")
    write(dir, "session00003", "/repo/z", [zero], model: "m/z")
    write(dir, "session00004", "/repo/n", [none], model: "m/n")

    ledger = read(dir)
    m1 = {10, 5, [cache_read: 2, cache_write: 1]}
    m2 = {20, 7, [cache_read: 3]}
    m3 = {30, 9, [cache_read: 4, cache_write: 2]}
    m0 = {0, 0, []}

    assert ledger.files == 4
    assert ledger.skipped_entries == 0

    for {label, actual, specs} <- [
          {"totals", ledger.totals, [m1, m2, m3, m0]},
          {"day 1", ledger.by_day["2026-11-01"], [m1]},
          {"day 2", ledger.by_day["2026-11-02"], [m2, m0]},
          {"day 3", ledger.by_day["2026-11-03"], [m3]},
          {"model a", ledger.by_model["m/a"], [m1, m3]},
          {"model b", ledger.by_model["m/b"], [m2]},
          {"project a", ledger.by_project["/repo/a"], [m1, m3]},
          {"project b", ledger.by_project["/repo/b"], [m2]},
          {"session 1", ledger.sessions["session00001"].totals, [m1, m3]},
          {"session 2", ledger.sessions["session00002"].totals, [m2]}
        ] do
      assert actual == add_all(specs), label
    end

    assert ledger.sessions["session00001"].prompt =~ "typed"
    assert ledger.sessions["session00002"].parent == "parent000001"
    assert %{input: 0, cost: nil, unknown: true} = ledger.sessions["session00003"].totals
    assert ledger.sessions["session00004"].totals == %Totals{}
  end

  test "window bounds, :cwd filter, :max_files cap, and option validation", %{tmp_dir: dir} do
    for {label, opts, expected} <- [
          {"reversed", [since: @until, until: @since], {:error, :invalid_window}},
          {"no until", [since: @since], {:error, :invalid_window}},
          {"no since", [until: @until], {:error, :invalid_window}},
          {"rel cwd", [since: @since, until: @until, cwd: "relative"], {:error, :invalid_cwd}}
        ] do
      assert Ledger.read(dir, opts) == expected, label
    end

    at_since = assistant("m1", "2026-11-01T00:00:00Z", "a", usage(1, 1))
    at_until = assistant("m2", "2026-11-04T00:00:00Z", "b", usage(2, 2))
    in_win = fn id -> assistant(id, "2026-11-02T10:00:00Z", "x", usage(3, 3)) end
    base = DateTime.to_unix(@since)

    write(dir, "session00001", "/repo/a", [at_since, at_until], updated_at: base + 100)
    write(dir, "session00002", "/repo/b", [in_win.("m3")], updated_at: base + 200)
    write(dir, "session00003", "/repo/b", [in_win.("m4")], updated_at: base + 300)
    write(dir, "session00004", "/repo/old", [in_win.("m5")], updated_at: base - 1)
    write(dir, "session00005", nil, [in_win.("m6")], updated_at: base + 50)

    all = read(dir)
    assert all.files == 4 and all.skipped_files == 0
    assert Map.has_key?(all.by_project, "(no project)")
    refute Map.has_key?(all.sessions, "session00004")

    by_cwd = read(dir, cwd: "/repo/a")
    assert by_cwd.files == 1 and by_cwd.skipped_files == 0
    assert %{input: 1, output: 1} = by_cwd.totals
    assert Map.keys(by_cwd.by_day) == ["2026-11-01"]
    assert Map.keys(by_cwd.sessions) == ["session00001"]

    capped = read(dir, max_files: 2)
    assert capped.files == 2 and capped.skipped_files == 2
    assert Enum.sort(Map.keys(capped.sessions)) == ["session00002", "session00003"]
  end

  test "tool calls, errors, wall times, and pre-window call attribution", %{tmp_dir: dir} do
    entries = [
      assistant_call("m0", "2026-10-31T23:59:59.000Z", "call_0", "grep", usage(5, 5)),
      tool_result("r0", "2026-11-01T00:00:01.000Z", "call_0", "grep"),
      assistant_call("m1", "2026-11-02T10:00:00.000Z", "call_1", "bash"),
      tool_result("m2", "2026-11-02T10:00:01.500Z", "call_1", "bash"),
      tool_result("m3", "2026-11-02T10:00:02.000Z", "call_2", "bash", error: true),
      assistant_call("m4", "2026-11-02T10:00:05.000Z", "call_3", "bash"),
      tool_result("m5", "2026-11-02T10:00:04.000Z", "call_3", "bash")
    ]

    write(dir, "session00001", "/repo", entries)
    ledger = read(dir)

    assert ledger.totals == %Totals{}
    assert %{calls: 1, max: 2_000} = ledger.tools["grep"]
    assert %{calls: 3, errors: 1, max: 1_500, buckets: %{11 => 1}} = bash = ledger.tools["bash"]
    assert Ledger.percentile(bash, 0.5) == 2_048
    assert Ledger.percentile(bash, 0.95) == 2_048
  end

  test "histogram buckets edges and keeps the exact max", %{tmp_dir: dir} do
    base = ~U[2026-11-02 10:00:00Z]
    tall = Integer.pow(2, 40)

    entries =
      [0, 1, 2, tall, tall + 1]
      |> Enum.with_index()
      |> Enum.flat_map(fn {wall, idx} ->
        at = base |> DateTime.add(wall, :millisecond) |> DateTime.to_iso8601()

        [
          assistant_call("c#{idx}", DateTime.to_iso8601(base), "call_#{idx}", "bash"),
          tool_result("r#{idx}", at, "call_#{idx}", "bash")
        ]
      end)

    write(dir, "session00001", "/repo", entries)
    opts = [since: ~U[2026-01-01 00:00:00Z], until: ~U[2100-01-01 00:00:00Z]]
    {:ok, ledger} = Ledger.read(dir, opts)

    assert %{buckets: %{0 => 1, 1 => 1, 2 => 1, 40 => 2}, max: max} = tool = ledger.tools["bash"]
    assert max == tall + 1
    assert Ledger.percentile(tool, 0.5) == 4
    assert Ledger.percentile(tool, 0.95) == tall + 1
  end

  test "hooks, denies, and skipped malformed entries", %{tmp_dir: dir} do
    valid_hook =
      {"2026-11-02T10:00:00Z",
       %{
         "type" => "hook",
         "point" => "before_tool",
         "turn_id" => "t1",
         "call_id" => "call_1",
         "hook" => "Helyx.Test.Hook",
         "answer" => "deny",
         "reason" => nil,
         "tool" => "bash",
         "arguments" => "{}",
         "arguments_cut" => false
       }}

    bad_hook =
      {"2026-11-02T10:00:01Z", %{"type" => "hook", "point" => "before_tool", "answer" => "deny"}}

    bad_ts = user("m1", "nope", "hi")
    bad_msg = msg("m2", "2026-11-02T10:00:02Z", "bogus", %{"content" => []})
    good = assistant("m3", "2026-11-02T10:00:03Z", "a", usage(1, 1))

    write(dir, "session00001", "/repo", [valid_hook, bad_hook, bad_ts, bad_msg, good])
    ledger = read(dir)

    assert ledger.hooks == %{{"before_tool", "deny"} => 1}
    assert ledger.denies == %{"bash" => 1}
    assert ledger.skipped_entries == 3
    assert ledger.totals.input == 1
  end
end
