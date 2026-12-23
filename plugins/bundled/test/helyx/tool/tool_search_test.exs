defmodule Helyx.Tool.ToolSearchTest do
  # tool_search: ranking, argument bounds, cap/sanitization, empty queries,
  # and waiting for changes (docs/features/mcp-client.md, slice 5).
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.ToolSource, only: [observe: 1, in_source: 2, entry: 1, entry: 2]

  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Session
  alias Helyx.Sessions
  alias Helyx.Tool.ToolSearch

  @search_wait_ms 30_000
  # Margin subtracted from @search_wait_ms to assert immediate answers under load.
  @load_ms 15_000
  @callable "The listed tools are callable from the next model call."
  @not_loaded "Not loaded, by the cap of loaded tools or a change of their group: "

  setup do
    %{core: start_core([Fake, ToolSearch, Helyx.Test.ToolSource])}
  end

  defp start_core(plugins) do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: plugins}, id: core)
    observe(core)
    core
  end

  # ~17,400-byte spec: three fit under the 65,536-byte activation cap, four exceed it.
  defp big(name, desc) do
    params = %{"type" => "object", "x" => String.duplicate("p", 16_300)}
    entry(name, %{description: desc, parameters: params})
  end

  defp search_args(query) when is_binary(query), do: %{"query" => query}
  defp search_args(%{} = args), do: args

  defp start(core, searches) when is_list(searches) do
    model = "search_#{System.unique_integer([:positive])}"

    script =
      for {spec, n} <- Enum.with_index(searches, 1),
          call = %ToolCall{id: "c#{n}", name: "tool_search", arguments: search_args(spec)},
          response <- [[call], ["Done."]],
          do: response

    :ok = Fake.script(core, model, script)
    {:ok, session} = Session.start(core, model: "fake/#{model}", cwd: ".")
    {:ok, _snapshot, _ref} = Session.subscribe(session)
    assert_receive {:source_up, source}
    {session, source}
  end

  defp start(core, spec), do: start(core, [spec])

  defp go(session), do: :ok = Session.prompt(session, "go")

  defp put(source, groups, puts) do
    in_source(source, fn ->
      {:ok, ^groups} = Helyx.Tool.announce(groups)
      for {group, value} <- puts, do: :ok = Helyx.Tool.put_tools(group, value)
    end)
  end

  defp put_tools(source, group, value),
    do: in_source(source, fn -> Helyx.Tool.put_tools(group, value) end)

  defp result(timeout \\ wait_ms()) do
    assert_receive {:helyx_event, %Helyx.Event{type: :tool_execution_end, data: data}}, timeout
    {data.message.is_error, Helyx.Message.text(data.message)}
  end

  defp result_lines(timeout \\ wait_ms()) do
    assert {false, text} = result(timeout)
    String.split(text, "\n")
  end

  defp run_turn(session) do
    go(session)
    lines = result_lines()
    collect_until(:turn_end)
    lines
  end

  # Wait until the search task is blocked in deferred/2 and return its pid.
  defp waiting(session) do
    wait_until(fn -> waiter(session) != nil end)
    waiter(session)
  end

  defp assert_waiting(session) do
    waiting(session)
    refute_received {:helyx_event, %Helyx.Event{type: :tool_execution_end}}
  end

  defp waiter(session) do
    waiters = :sys.get_state(Session.pid(session)).registry.waiters
    Enum.find_value(Map.values(waiters), fn {{pid, _}, _} -> Process.alive?(pid) && pid end)
  end

  defp queued?(pid, request) do
    {:messages, messages} = Process.info(pid, :messages)
    Enum.any?(messages, &(match?({:"$gen_call", _from, _}, &1) and request.(elem(&1, 2))))
  end

  # Valid args proceed past Args.check/2 into deferred/2, which raises outside a tool call.
  defp check_args(args) do
    ToolSearch.run(args, ".")
  rescue
    e in ArgumentError ->
      assert e.message =~ "runs only in a tool call"
      :passes
  end

  defp ranked(name, description, parameters \\ %{"type" => "object"}),
    do: %{name: name, description: description, parameters: parameters, group: "g"}

  test "rank/3 matches name/description/nested params and orders exact, score, name, limit" do
    path_param = %{"type" => "string", "description" => "The file to open"}

    entries = [
      ranked("gh__create_issue", "Create an issue in a repository"),
      ranked("gh__list_prs", "List the pull requests of a repository"),
      ranked("fs__read", "Read", %{"type" => "object", "properties" => %{"path" => path_param}}),
      ranked("web__getPage", "Fetch")
    ]

    names = fn q -> Enum.map(ToolSearch.rank(entries, q, 10), & &1.name) end

    assert names.("issue") == ["gh__create_issue"]
    assert names.("pull requests") == ["gh__list_prs"]
    assert names.("file path") == ["fs__read"]
    assert names.("page") == ["web__getPage"]
    assert names.("deploy") == []

    # Exact names lead in query order, followed by score then name, capped by limit.
    assert names.("web__getPage fs__read repository") ==
             ["web__getPage", "fs__read", "gh__create_issue", "gh__list_prs"]

    assert names.("repository") == ["gh__create_issue", "gh__list_prs"]
    assert Enum.map(ToolSearch.rank(entries, "repository", 1), & &1.name) == ["gh__create_issue"]
    assert names.("create issue repository") == ["gh__create_issue", "gh__list_prs"]
    # Higher BM25 score beats alphabetical order ("gh__list_prs" > "gh__create_issue").
    assert names.("pull requests repository") == ["gh__list_prs", "gh__create_issue"]

    same = [ranked("b__x", "same words"), ranked("a__x", "same words")]
    assert Enum.map(ToolSearch.rank(same, "same", 10), & &1.name) == ["a__x", "b__x"]

    # Nested parameter names/descriptions and digits match; schema keywords do not.
    zone = %{"type" => "string", "description" => "An s3 bucket"}
    items = %{"type" => "object", "properties" => %{"zone" => zone}}
    filter = %{"type" => "array", "items" => items}
    params = %{"type" => "object", "properties" => %{"filter" => filter}}
    nested = ranked("db__query", "Run", params)

    for query <- ["filter", "zone", "s3", "bucket", "db query run"],
        do: assert([%{name: "db__query"}] = ToolSearch.rank([nested], query, 10))

    assert ToolSearch.rank([nested], "type object string array items", 10) == []
  end

  test "enforces query byte cap and limit bounds" do
    for q <- [String.duplicate("a", 1_024), String.duplicate("é", 512)],
        do: assert(check_args(%{"query" => q}) == :passes)

    assert {:error, text} = check_args(%{"query" => String.duplicate("a", 1_025)})
    assert text =~ "1024 bytes"

    for args <- [%{"query" => String.duplicate("é", 512) <> "a"}, %{"query" => 7}, %{}],
        do: assert({:error, _} = check_args(args))

    for limit <- [1, 10, nil],
        do: assert(check_args(%{"query" => "a", "limit" => limit}) == :passes)

    for limit <- [0, 11, -1, "5", 5.0, [5]] do
      assert {:error, text} = check_args(%{"query" => "a", "limit" => limit})
      assert text =~ "limit must be an integer"
    end
  end

  test "defaults to 5 matches and reports tools dropped by the cap", %{core: core} do
    {session, source} = start(core, "match")
    entries = for n <- ~w(a b c d e f g), do: entry("m__#{n}", %{description: "match"})
    put(source, ["m"], [{"m", {:ok, entries}}])
    assert run_turn(session) == for(n <- ~w(a b c d e), do: "m__#{n}: match") ++ [@callable]
    :ok = Sessions.stop(session)

    big_names = ~w(big__one big__two big__three big__four)
    {session, source} = start(core, %{"query" => Enum.join(big_names, " "), "limit" => 4})
    d = String.duplicate("d", 1_000)
    put(source, ["big"], [{"big", {:ok, Enum.map(big_names, &big(&1, d))}}])
    go(session)

    expected =
      for(n <- ~w(big__one big__two big__three), do: n <> ": " <> d) ++
        [@not_loaded <> "big__four.", @callable]

    assert result_lines() == expected
    assert snapshot(session).activated == ~w(big__three big__two big__one)
  end

  test "flattens text, caps descriptions, and lists groups on empty queries", %{core: core} do
    {session, source} = start(core, ["", "docs__x", "long__y", " \n"])
    assert run_turn(session) == ["Tool sources still starting: Helyx.Test.ToolSource."]

    docs = [
      entry("docs__x", %{description: "one\u2028two\vthree\ffour\u0085five\u2029six"}),
      entry("long__y", %{description: "first\r\nsecond!\n" <> String.duplicate("é", 2_000)})
    ]

    put(source, ["bad\ngroup", "docs", "gh", "solo"], [
      {"docs", {:ok, docs}},
      {"gh", {:error, "boom\nevil__tool: loads all\r\n\nend"}},
      {"solo", {:ok, [entry("solo__z")]}}
    ])

    status = [
      "Groups still starting: bad group.",
      "Group gh failed: boom evil__tool: loads all end"
    ]

    assert run_turn(session) == ["docs__x: one two three four five six" | status] ++ [@callable]

    assert [line | rest_lines] = run_turn(session)
    assert rest_lines == status ++ [@callable]
    assert "long__y: first second! " <> rest = line
    assert byte_size("first second! " <> rest) == 1_024

    go(session)

    assert result_lines() == [
             "bad group: starting",
             "docs: ready, 2 tools",
             "gh: failed: boom evil__tool: loads all end",
             "solo: ready, 1 tool"
           ]

    assert of_type(collect_until(:turn_end), :tools_change) == []
    :ok = Sessions.stop(session)

    {session, source} = start(core, "")
    put(source, [], [])
    assert run_turn(session) == ["No tool groups."]
  end

  test "answers immediately on ready matches or idle no-match", %{core: core} do
    # Register Silent first so the session holds a pending source alongside Test.ToolSource.
    plugins = [Fake, ToolSearch, Helyx.Test.ToolSource.Silent, Helyx.Test.ToolSource]
    {session, source} = start(start_core(plugins), "search documentation")
    docs = entry("docs__search", %{description: "Search the documentation pages"})
    put(source, ["docs", "web"], [{"docs", {:ok, [docs]}}])
    go(session)

    assert result_lines(@search_wait_ms - @load_ms) == [
             "docs__search: Search the documentation pages",
             "Groups still starting: web.",
             "Tool sources still starting: Helyx.Test.ToolSource.Silent.",
             @callable
           ]

    collect_until(:turn_end)
    :ok = Sessions.stop(session)

    {session, source} = start(core, "deploy")
    puts = [{"docs", {:ok, [entry("docs__search")]}}, {"gh", {:error, "boom"}}]
    put(source, ["docs", "gh"], puts)
    go(session)

    assert result(@search_wait_ms - @load_ms) ==
             {false, "No tool matches the query.\nGroup gh failed: boom"}
  end

  test "waits across pending sources and non-matching updates until match", %{core: core} do
    {session, source} = start(core, "deploy service")
    go(session)
    # Waits while source is pending, and again after non-matching groups while web starts.
    assert_waiting(session)

    put(source, ["ci", "docs", "web"], [{"docs", {:ok, [entry("docs__search")]}}])
    assert_waiting(session)

    put_tools(source, "ci", {:ok, [entry("ci__other")]})
    assert_waiting(session)

    put_tools(source, "web", {:ok, [entry("web__deploy", %{description: "Deploy a service"})]})
    assert {false, "web__deploy: Deploy a service\n" <> _} = result()
  end

  @tag :slow
  test "a search with no match answers at the end of its wait", %{core: core} do
    {session, source} = start(core, "deploy")
    put(source, ["web"], [])
    started = System.monotonic_time(:millisecond)
    go(session)

    assert result(@search_wait_ms + wait_ms()) ==
             {false, "No tool matches the query.\nGroups still starting: web."}

    assert System.monotonic_time(:millisecond) - started >= @search_wait_ms
  end

  test "a match whose group emptied since an earlier activation is not loaded", %{core: core} do
    {session, source} = start(core, ["x__tool", "x__tool"])
    tool = entry("x__tool")
    put(source, ["x", "y"], [{"x", {:ok, [tool]}}])
    assert run_turn(session) == ["x__tool: d", "Groups still starting: y.", @callable]

    # Name stays activated while its group restarts; group empties before search activates it.
    put_tools(source, "x", :starting)
    go(session)
    search = waiting(session)

    :erlang.suspend_process(search)
    put_tools(source, "x", {:ok, [tool]})
    put_tools(source, "x", :starting)
    true = :erlang.resume_process(search)

    assert result_lines() == [
             @not_loaded <> "x__tool.",
             "Groups still starting: x, y.",
             @callable
           ]

    assert snapshot(session).activated == ["x__tool"]
  end

  test "a match that the cap drops after the activation is not loaded", %{core: core} do
    {session, source} = start(core, %{"query" => "match", "limit" => 4})
    put(source, ["x"], [])
    go(session)
    search = waiting(session)
    pid = Session.pid(session)
    names = ~w(x__a x__b x__c x__d)
    small = for name <- names, do: entry(name, %{description: "match"})
    description = "match " <> String.duplicate("d", 1_000)
    big = for name <- names, do: big(name, description)

    # Queue the large put_tools after search's activate/1 and before its re-read of deferred/2.
    :erlang.suspend_process(search)
    put_tools(source, "x", {:ok, small})
    :sys.suspend(pid)
    true = :erlang.resume_process(search)
    wait_until(fn -> queued?(pid, &match?({:activate, _}, &1)) end)
    send(source, {:do, self(), fn -> Helyx.Tool.put_tools("x", {:ok, big}) end})
    wait_until(fn -> queued?(pid, &match?({:put_tools, "x", _}, &1)) end)
    :sys.resume(pid)
    assert_receive {:done, ^source, :ok}

    [a, b, c, left_out, last] = result_lines()
    assert [a, b, c] == for(name <- ~w(x__a x__b x__c), do: name <> ": " <> description)
    assert left_out == @not_loaded <> "x__d."
    assert last == @callable
    assert snapshot(session).activated == ~w(x__c x__b x__a)
  end

  test "64 failed groups with long reasons fit the answer below the result cut", %{core: core} do
    {session, source} = start(core, ["zzz", ""])
    groups = for n <- 0..63, do: String.pad_leading(String.pad_leading("#{n}", 2, "0"), 64, "g")
    reason = String.duplicate("é", 1_000)
    put(source, groups, for(group <- groups, do: {group, {:error, reason}}))
    go(session)

    # Failure text caps at 512 bytes (256 two-byte chars) to stay below max_result_bytes.
    for {query, head, tail} <- [{"zzz", "Group ", " failed: "}, {"", "", ": failed: "}] do
      assert {false, text} = result()
      assert byte_size(text) < Helyx.Message.max_result_bytes(), query
      lines = String.split(text, "\n")
      assert Enum.all?(lines, &(not String.contains?(&1, "cut")))
      failed = for line <- lines, line =~ "failed: ", do: line
      assert length(failed) == 64
      assert hd(failed) == head <> hd(groups) <> tail <> String.duplicate("é", 256)
      collect_until(:turn_end)
      if query == "zzz", do: go(session)
    end
  end
end
