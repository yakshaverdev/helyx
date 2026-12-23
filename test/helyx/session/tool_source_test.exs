defmodule Helyx.Session.ToolSourceTest do
  # Tool sources in Core: the source process, the registry, `launch/1`,
  # and the ends (docs/features/mcp-client.md, slice 2).
  use ExUnit.Case, async: true

  import Helyx.Test.Events

  import Helyx.Test.SessionCase,
    only: [await: 2, final_text: 1, mailbox: 1, start_core: 1, start_core: 2, stop_session: 2]

  import Helyx.Test.SourceCase

  alias __MODULE__.OtherSource
  alias Helyx.Session
  alias Helyx.Test.Source

  @plugins [Helyx.Test.Provider, Helyx.Test.Tool.Upcase, Source]

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    core = start_core(@plugins, sessions_dir: dir)
    observe(core)
    %{core: core}
  end

  # A session, its source process, and its subscription monitor ref.
  defp start(core, opts \\ []) do
    {:ok, session} = Session.start(core, Keyword.put_new(opts, :model, "test/tools"))
    id = session.id
    cwd = Keyword.get(opts, :cwd)
    assert_receive {:source_up, src, %{session_id: ^id, core: ^core, cwd: ^cwd}}
    {:ok, _snapshot, ref} = Session.subscribe(session)
    {session, src, ref}
  end

  defp stop(session, ref) do
    Process.demonitor(ref, [:flush])
    stop_session(session, &GenServer.stop/1)
  end

  defp hands(session), do: :sys.get_state(Session.pid(session)).hands
  defp announce(src, groups), do: in_source(src, fn -> Helyx.Tool.announce(groups) end)
  defp put_tools(src, group, val), do: in_source(src, fn -> Helyx.Tool.put_tools(group, val) end)
  defp launch_now(src, fun), do: in_source(src, fn -> Helyx.Tool.launch(fun) end)
  defp pad(prefix, n, width), do: prefix <> String.pad_leading("#{n}", width, "0")

  # A server Task of `src` that holds `handle`, then runs `then`.
  defp launch(src, handle, then \\ fn -> Process.sleep(:infinity) end) do
    test = self()

    ref =
      launch_now(src, fn ->
        Helyx.Tool.hold(handle)
        send(test, {:held, self()})
        then.()
      end)

    assert_receive {:source_got, ^src, {^ref, {:ok, pid}}}
    assert_receive {:held, ^pid}
    {ref, pid}
  end

  # Blocks the hands inside a slow release and returns `{ref, blocker, release_pid}`.
  defp hold_release(src) do
    {ref, blocker} = launch(src, {:block, self(), :slow})
    Process.exit(blocker, :kill)
    assert_receive {:releasing, :slow, release}
    {ref, blocker, release}
  end

  defp finish_blocked_call(session, release) do
    :ok = Session.prompt(session, "go")
    hands = hands(session)
    has_run? = fn -> Enum.any?(mailbox(hands), &match?({:"$gen_cast", {:run, _, _, _}}, &1)) end
    await(has_run?, "hands to queue :run")
    send(release, :go)
    final_text(collect_until(:turn_end))
  end

  defp two_sources_core do
    core = start_core([Helyx.Test.Provider, Source, OtherSource])
    observe(core)
    core
  end

  defp start_two(core, model \\ "test/tools") do
    {:ok, session} = Session.start(core, model: model)
    id = session.id
    assert_receive {:source_up, one, %{session_id: ^id}}
    assert_receive {:source_up, two, %{session_id: ^id}}
    {:ok, _snapshot, ref} = Session.subscribe(session)
    sources = :sys.get_state(Session.pid(session)).sources
    [a, b] = Enum.sort_by([one, two], &(sources[&1] == OtherSource))
    {session, a, b, ref}
  end

  defp overflow_notice(core, a_groups, b_groups) do
    {session, a, b, ref} = start_two(core)
    assert {:ok, _kept} = announce(a, a_groups)
    assert announce(b, b_groups) == {:ok, []}
    text = notice()
    stop(session, ref)
    text
  end

  defp listed_names(notice_text) do
    [_head, names] = String.split(notice_text, ": ", parts: 2)
    String.split(names, ", ")
  end

  test "put tools reach context, run on source, and are non-concurrent", %{core: core} do
    {session, src, ref} = start(core)
    assert :ok = put(src, "g", [entry("g__echo")])
    assert :sys.get_state(Session.pid(session)).registry.tools["g__echo"] == {Source, false}
    assert turn_text(session) == "g__echo,upcase"
    :ok = Session.set_model(session, "test/call.g__echo")
    assert turn_text(session) == "ran g__echo from #{inspect(src)}"
    stop(session, ref)

    # The hands know a tool before any context holds it; the first context is of this turn.
    {session, src, _ref} = start(core, model: "test/call.g__now")
    assert :ok = put(src, "g", [entry("g__now")])
    assert turn_text(session) == "ran g__now from #{inspect(src)}"
  end

  test "entries over bounds or JSON param cap are rejected alone", %{core: core} do
    {session, src, _ref} = start(core)
    d = &String.duplicate/2
    long = d.("x", 53)
    # `{"type":"object","x":""}` is 24 bytes; `é` is 2 bytes and 2 in JSON.
    params = fn s -> %{"type" => "object", "x" => s} end

    entries = [
      entry("g__ok"),
      entry(d.("n", 52)),
      entry("g__é"),
      entry(long),
      entry("g__bad.name"),
      entry("g__desc", %{description: d.("é", 2_049)}),
      entry("g__desc_bytes", %{description: <<"d", 255>>}),
      entry("g__desc_max", %{description: d.("d", 4_096)}),
      entry("g__desc_over", %{description: d.("d", 4_097)}),
      entry("g__desc_multi", %{description: d.("é", 2_048)}),
      entry("g__params", %{parameters: %{"type" => "string"}}),
      entry("g__params_big", %{parameters: params.(d.("p", 16_384))}),
      entry("g__params_atom", %{parameters: %{type: "object"}}),
      entry("g__at", %{parameters: params.(d.("p", 16_360))}),
      entry("g__under", %{parameters: params.(d.("p", 16_359))}),
      entry("g__over", %{parameters: params.(d.("p", 16_361))}),
      entry("g__multi", %{parameters: params.(d.("é", 8_180))}),
      entry("g__multi_over", %{parameters: params.(d.("é", 8_180) <> "p")}),
      entry("g__exposure", %{exposure: :hidden}),
      %{name: "g__partial"},
      :not_a_map
    ]

    assert :ok = put(src, "g", entries)
    text = notice()
    kept = "g__at,g__desc_max,g__desc_multi,g__multi,g__ok,g__under,#{d.("n", 52)},upcase"
    assert turn_text(session) == kept
    assert text =~ "tool group g: 14 tools were left out"
    assert text =~ "g__desc: a description"
    assert text =~ "g__params_big: parameters"
    assert text =~ "g__over: parameters"
    assert text =~ "g__exposure: an exposure"
    refute text =~ long
  end

  test "a name clash keeps the earlier tool", %{core: core} do
    {session, src, _ref} = start(core)
    assert {:ok, ["a", "b"]} = announce(src, ["a", "b"])
    assert :ok = put_tools(src, "a", {:ok, [entry("shared"), entry("shared")]})
    assert :ok = put_tools(src, "b", {:ok, [entry("upcase"), entry("shared")]})
    assert notice() =~ "tool group a: 1 tools were left out: shared: the name is taken"
    assert notice() =~ "tool group b: 2 tools were left out"
    # `upcase` is still the fixed tool, and `shared` the tool of group a.
    tools = :sys.get_state(hands(session)).tools
    assert tools["upcase"] == Helyx.Test.Tool.Upcase
    assert tools["shared"] == Source and map_size(tools) == 2
  end

  test "1,024-tool cap counts only kept entries and rejects overflow whole", %{core: core} do
    {session, src, _ref} = start(core)
    assert {:ok, ["a", "b", "c"]} = announce(src, ["a", "b", "c"])
    assert :ok = put_tools(src, "a", {:ok, for(n <- 1..1_023, do: entry("a__#{n}"))})
    # With 1 slot free, a 2-entry group is rejected whole (no partial acceptance).
    assert :ok = put_tools(src, "c", {:ok, [entry("c__one"), entry("c__two")]})
    assert notice() == "tool group c: the session holds at most 1024 source tools"
    # Invalid entries do not count toward 1,024; 1 kept + 1 invalid fills the last slot.
    assert :ok = put_tools(src, "b", {:ok, [entry("b__one"), entry("b.bad")]})
    assert notice() =~ "tool group b: 1 tools were left out"
    tools = String.split(turn_text(session), ",")
    assert length(tools) == 1_025 and "b__one" in tools
    refute "c__one" in tools or "c__two" in tools

    # A single group can hold all 1,024 entries on its own.
    assert :ok = put_tools(src, "b", :starting)
    assert :ok = put_tools(src, "a", {:ok, for(n <- 1..1_024, do: entry("a__#{n}"))})
    assert length(String.split(turn_text(session), ",")) == 1_025
  end

  test "group announcements enforce name bounds, 64-group cap, and order", %{core: core} do
    # 64-byte ASCII and multibyte names pass and start as `:starting` with no tools.
    {session, src, ref} = start(core)
    sized = [String.duplicate("g", 64), String.duplicate("é", 32), "g"]
    assert announce(src, sized) == {:ok, Enum.sort(sized)}
    registry = :sys.get_state(Session.pid(session)).registry
    for g <- sized, do: assert(registry.groups[{Source, g}] == %{state: :starting, entries: []})
    stop(session, ref)

    # Exactly 64 groups need no notice; 65 leave one out.
    g64 = for n <- 1..64, do: "g#{n}"
    {session, src, ref} = start(core)
    assert announce(src, g64) == {:ok, Enum.sort(g64)}
    refute_receive {:helyx_event, %Helyx.Event{type: :notice}}, 100
    stop(session, ref)

    {session, src, ref} = start(core)
    assert announce(src, ["z" | g64]) == {:ok, Enum.sort(g64)}
    assert notice() =~ "1 tool groups over the cap of 64 were left out: z"
    stop(session, ref)

    # Past 64 groups the first by name order stay; putting an unkept group exits the source.
    {session, src, ref} = start(core)
    padded = for n <- 1..66, do: pad("g", n, 2)
    assert announce(src, Enum.reverse(padded)) == {:ok, Enum.take(padded, 64)}
    assert notice() =~ "2 tool groups over the cap of 64 were left out: g65, g66"
    monitor = Process.monitor(src)
    send(src, {:do, self(), fn -> Helyx.Tool.put_tools("g65", :starting) end})
    assert_receive {:DOWN, ^monitor, :process, ^src, {:bad_source_call, :put_tools}}
    stop(session, ref)
  end

  test "invalid source calls and calls outside a source exit", %{core: core} do
    assert catch_exit(Helyx.Tool.notice("x")) == :not_a_tool_source
    assert catch_exit(Helyx.Tool.announce(["g"])) == :not_a_tool_source
    assert catch_exit(Helyx.Tool.put_tools("g", :starting)) == :not_a_tool_source
    assert catch_exit(Helyx.Tool.launch(fn -> :ok end)) == :not_a_tool_source

    for call <- [
          {:announce, [["g"]], :announce, [["h"]]},
          {:put_tools, ["g", :starting]},
          {:announce, [["g"]], :put_tools, ["g", :ready]},
          {:announce, [["g", "g"]]},
          {:announce, [["", "g"]]},
          {:announce, [[String.duplicate("g", 65)]]},
          {:announce, [[String.duplicate("é", 32) <> "g"]]},
          {:announce, [[<<"g", 255>>]]},
          {:announce, ["g"]},
          {:announce, [["g" | "h"]]},
          {:announce, [["g"]], :put_tools, ["g", {:ok, :x}]},
          {:announce, [["g"]], :put_tools, ["g", {:error, :x}]},
          {:notice, [<<"a", 255>>]},
          {:notice, [:text]}
        ] do
      {session, src, ref} = start(core)
      monitor = Process.monitor(src)
      send(src, {:do, self(), fn -> run_bad_call(call) end})
      assert_receive {:DOWN, ^monitor, :process, ^src, {:bad_source_call, _}}
      stop(session, ref)
    end
  end

  defp run_bad_call({f, a}), do: apply(Helyx.Tool, f, a)
  defp run_bad_call({f1, a1, f2, a2}), do: apply(Helyx.Tool, f1, a1) && apply(Helyx.Tool, f2, a2)

  test "notices and error/starting puts cap UTF-8 at 2,000 bytes", %{core: core} do
    {session, src, _ref} = start(core)
    assert :ok = in_source(src, fn -> Helyx.Tool.notice("the config was refused") end)
    assert_receive {:helyx_event, %Helyx.Event{type: :notice, turn_id: nil, data: %{text: text}}}
    assert text == "the config was refused"

    assert :ok = in_source(src, fn -> Helyx.Tool.notice(String.duplicate("é", 1_500)) end)
    cut = notice()
    assert byte_size(cut) == 2_000 and String.valid?(cut)

    group = String.duplicate("é", 32)
    assert {:ok, ["g", ^group]} = announce(src, ["g", group])
    assert :ok = put_tools(src, group, {:ok, for(_ <- 1..200, do: entry("upcase"))})
    assert :ok = put_tools(src, "g", {:ok, [entry("g__one")]})
    rejected = notice()
    assert byte_size(rejected) in 1_991..2_000 and String.valid?(rejected)
    assert turn_text(session) == "g__one,upcase"

    # The cut at 2,000 bytes falls inside a 2-byte character, which goes.
    assert :ok = put_tools(src, "g", {:error, "a" <> String.duplicate("é", 1_500)})
    {:error, kept} = :sys.get_state(Session.pid(session)).registry.groups[{Source, "g"}].state
    assert byte_size(kept) == 1_999 and String.valid?(kept)
    assert turn_text(session) == "upcase"

    assert :ok = put_tools(src, "g", {:ok, [entry("g__two")]})
    assert :ok = put_tools(src, "g", :starting)
    assert turn_text(session) == "upcase"
    assert map_size(:sys.get_state(hands(session)).tools) == 1
  end

  test "a source crash removes its groups and releases its handles", %{core: core} do
    {session, src, _ref} = start(core)
    assert {:ok, ["g", "h"]} = announce(src, ["g", "h"])
    assert :ok = put_tools(src, "g", {:ok, [entry("g__one")]})
    assert :ok = put_tools(src, "h", {:ok, [entry("h__one")]})
    {_ref, server} = launch(src, {:test, self(), :server})
    monitor = Process.monitor(server)
    test = self()
    in_source(src, fn -> Helyx.Tool.hold({:test, test, :source}) end)
    send(src, {:do, self(), fn -> raise "boom" end})

    assert_receive {:DOWN, ^monitor, :process, ^server, _reason}
    assert_receive {:released, :server, :deliver}
    assert_receive {:released, :source, :deliver}
    assert notice() == "tool group g ended: its tools left the session"
    assert notice() == "tool group h ended: its tools left the session"
    assert turn_text(session) == "upcase"
  end

  test "server Tasks release holds, block after unconfirmed, and cap at 16", %{core: core} do
    {session, src, sub_ref} = start(core)
    {ref, server} = launch(src, {:test, self(), :one}, fn -> :done end)
    assert_receive {:released, :one, :deliver}
    assert_receive {:source_got, ^src, {^ref, :released, :ok}}
    refute Process.alive?(server)

    {stuck_ref, _server} = launch(src, {:stuck, :one}, fn -> :done end)
    assert_receive {:source_got, ^src, {^stuck_ref, :released, :unconfirmed}}
    next_ref = launch_now(src, fn -> :ok end)
    assert_receive {:source_got, ^src, {^next_ref, {:error, :unconfirmed}}}
    stop(session, sub_ref)

    {_session, src, _ref} = start(core)
    for n <- 1..16, do: launch(src, {:test, self(), n})
    over_ref = launch_now(src, fn -> :ok end)
    assert_receive {:source_got, ^src, {^over_ref, {:error, :too_many_tasks}}}
  end

  test "hands release runs off-source, gates replies, and drops dead launches", %{core: core} do
    {session, src, sub_ref} = start(core)
    {blocker_ref, blocker, release} = hold_release(src)
    # The hands release in their own process; the source sees the link exit at
    # once, stays free, and gets :released only after the release finishes.
    assert_receive {:source_got, ^src, {:EXIT, ^blocker, :killed}}
    refute_received {:source_got, ^src, {^blocker_ref, :released, _}}

    ref = launch_now(src, fn -> Process.sleep(:infinity) end)
    assert in_source(src, fn -> :pong end) == :pong
    refute_received {:source_got, ^src, {^ref, _}}

    send(release, :go)
    assert_receive {:released, :slow, :deliver}
    assert_receive {:source_got, ^src, {^blocker_ref, :released, :ok}}
    assert_receive {:source_got, ^src, {^ref, {:ok, late}}}

    # A late Task that the source kills goes, and its release follows.
    in_source(src, fn -> Process.exit(late, :kill) end)
    assert_receive {:source_got, ^src, {^ref, :released, :ok}}
    refute Process.alive?(late)
    stop(session, sub_ref)

    # A launch whose source ended before the hands took it runs nothing.
    {_session, src, _ref} = start(core)
    {_ref, _blocker, release} = hold_release(src)
    test = self()
    launch_now(src, fn -> send(test, :ran) end)
    Process.exit(src, :kill)
    send(release, :go)
    assert_receive {:released, :slow, :deliver}
    refute_receive :ran, 200
  end

  test "source exits end blocked Tasks and trap signals until hands kill", %{core: core} do
    for {label, reason} <- [kill: :killed, return: :shutdown, exit_normal: :shutdown] do
      {session, src, ref} = start(core)
      {_ref, server} = launch(src, {:test, self(), label})
      :erlang.suspend_process(server)
      monitor = Process.monitor(src)
      stop_source(src, label)
      assert_receive {:DOWN, ^monitor, :process, ^src, ^reason}
      assert_receive {:released, ^label, :deliver}
      refute Process.alive?(server), "#{label}: server still alive"
      assert Process.alive?(Session.pid(session)), "#{label}: session died"
      stop(session, ref)
    end

    # A non-kill exit signal reaches the source as a message; killing hands ends it.
    {session, src, _ref} = start(core)
    Process.exit(src, {:shutdown, :elsewhere})
    assert_receive {:source_got, ^src, {:EXIT, _pid, {:shutdown, :elsewhere}}}
    assert Process.alive?(src)
    monitor = Process.monitor(src)
    Process.exit(hands(session), :kill)
    assert_receive {:DOWN, ^monitor, :process, ^src, :killed}
  end

  defp stop_source(src, :kill), do: Process.exit(src, :kill)
  defp stop_source(src, :return), do: send(src, :return)
  defp stop_source(src, :exit_normal), do: send(src, {:do, self(), fn -> exit(:normal) end})

  test "abort keeps source alive, stop cancels handles, and resume restarts", %{core: core} do
    dir = Helyx.Core.config(core, :sessions_dir)
    {session, src, ref} = start(core, model: "test/hang", sessions_dir: dir)
    id = session.id
    {_ref, server} = launch(src, {:test, self(), :server})
    test = self()
    in_source(src, fn -> Helyx.Tool.hold({:test, test, :source}) end)

    :ok = Session.prompt(session, "go")
    assert_receive {:helyx_event, %Helyx.Event{type: :turn_start}}
    :ok = Session.abort(session)
    collect_until(:turn_end)
    assert Process.alive?(src) and Process.alive?(server)
    refute_received {:released, :server, _}

    Process.demonitor(ref, [:flush])
    :ok = Helyx.Sessions.stop(session)
    assert_receive {:released, :server, :cancel}
    assert_receive {:released, :source, :cancel}

    {:ok, resumed, _} = Session.resume(core, sessions_dir: dir, id: id)
    assert_receive {:source_up, _src, %{session_id: ^id}}
    assert Process.alive?(Session.pid(resumed))
  end

  test "Core refuses invalid Tool plugins" do
    # Tool plugins missing callbacks or mixing fixed-tool and source callbacks.
    for {name, callbacks} <- [
          {Neither, [:run]},
          {Both, [:name, :description, :parameters, :source, :run]},
          {NoDescription, [:name, :parameters, :run]},
          {NoRun, [:name, :description, :parameters]},
          {SourceNoRun, [:source]},
          {SourceDescription, [:source, :description, :run]}
        ] do
      mod = plugin(name, callbacks)
      core_name = :"bad_#{System.unique_integer([:positive])}"
      result = Helyx.Core.start_link(name: core_name, plugins: [Helyx.Test.Provider, mod])
      assert result == {:error, {:invalid_tool_plugin, mod}}, inspect({name, result})
    end
  end

  @callbacks %{
    name: quote(do: def(name, do: "tool")),
    description: quote(do: def(description, do: "d")),
    parameters: quote(do: def(parameters, do: %{})),
    source: quote(do: def(source(_info), do: :ok)),
    run: quote(do: def(run(_args, _cwd), do: {:ok, ""}))
  }

  defp plugin(name, callbacks) do
    body = Enum.map(callbacks, &@callbacks[&1])

    ast =
      quote do
        @behaviour Helyx.Tool
        unquote_splicing(body)
      end

    mod = Module.concat(__MODULE__, name)
    {{:module, mod, _, _}, _} = Code.with_diagnostics(fn -> Module.create(mod, ast, __ENV__) end)
    mod
  end

  defmodule Unavailable do
    @moduledoc false
    # A tool source whose `check/0` fails.
    @behaviour Helyx.Tool
    @impl true
    def source(_info), do: Process.sleep(:infinity)
    @impl true
    def check, do: {:error, "the program is missing"}
    @impl true
    def run(_args, _cwd), do: {:ok, ""}
  end

  defmodule SourceOfCall do
    @moduledoc false
    use Helyx.Test.Tool, name: "source_of_call", description: "Gives the source of its call."
    @impl true
    def run(_args, _cwd), do: {:ok, inspect(Helyx.Tool.context().source)}
  end

  defmodule OtherSource do
    @moduledoc false
    # A second tool source, driven as `Helyx.Test.Source`.
    @behaviour Helyx.Tool
    @impl true
    defdelegate source(info), to: Source
    @impl true
    defdelegate run(args, cwd), to: Source
    @impl true
    defdelegate release(handles, mode, deadline), to: Source
  end

  test "startup runs check/0, skips explicit tools, and sets nil source", %{core: core} do
    # A session that names its tools opens no source.
    {:ok, session} = Session.start(core, model: "test/tools", tools: ["upcase"])
    tasks = :sys.get_state(hands(session)).tasks
    refute Enum.any?(tasks, fn {_ref, entry} -> match?({:source, _plugin}, entry.kind) end)
    refute_received {:source_up, _, _}

    # The check/0 of a tool source runs at session start.
    unavailable_core = start_core([Helyx.Test.Provider, Unavailable])

    assert Session.start(unavailable_core, model: "test/ok") ==
             {:error, {:tool_unavailable, inspect(Unavailable), "the program is missing"}}

    # A fixed tool's call has no source.
    fixed_core = start_core([Helyx.Test.Provider, SourceOfCall])
    {:ok, fixed_session} = Session.start(fixed_core, model: "test/call.source_of_call")
    {:ok, _snapshot, _ref} = Session.subscribe(fixed_session)
    assert turn_text(fixed_session) == "nil"
  end

  test "calls taken after a source ends return unknown even after a tool map", %{core: core} do
    {session, src, ref} = start(core, model: "test/call.g__echo")
    assert :ok = put(src, "g", [entry("g__echo")])
    # The provider process runs before the hands are held: the hands start it.
    ran = "ran g__echo from #{inspect(src)}"
    assert turn_text(session) == ran

    # The hands release in their own process; the end of the source and the
    # call wait behind it, in that order.
    {_ref, _blocker, release} = hold_release(src)
    monitor = Process.monitor(src)
    Process.exit(src, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^src, :killed}
    src_hands = hands(session)

    await(
      fn -> Enum.any?(mailbox(src_hands), &match?({:DOWN, _, :process, ^src, :killed}, &1)) end,
      "hands to queue :DOWN"
    )

    assert finish_blocked_call(session, release) == "#{ran}|unknown tool: g__echo"
    assert_receive {:released, :slow, :deliver}
    stop(session, ref)

    # A tool map that still names a source that ended runs none of its tools.
    {session, a, b, _ref} = start_two(two_sources_core(), "test/call.a__echo")
    assert :ok = put(a, "a", [entry("a__echo")])
    ran_a = "ran a__echo from #{inspect(a)}"
    assert turn_text(session) == ran_a
    {_ref, _blocker, release} = hold_release(b)
    monitor = Process.monitor(a)
    Process.exit(a, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^a, :killed}
    two_hands = hands(session)

    await(
      fn -> Enum.any?(mailbox(two_hands), &match?({:DOWN, _, :process, ^a, :killed}, &1)) end,
      "hands to queue :DOWN"
    )

    assert :ok = put(b, "b", [entry("b__one")])
    assert finish_blocked_call(session, release) == "#{ran_a}|unknown tool: a__echo"
  end

  test "64-group cap spans sources and left-out notices keep whole names in 2,000 bytes" do
    two_core = two_sources_core()

    # Cap counts groups across every source; a source puts only to groups it kept.
    {session, a, b, ref} = start_two(two_core)
    a_groups = for n <- 1..60, do: "a#{n}"
    b_groups = for n <- 1..10, do: pad("b", n, 2)
    assert announce(a, a_groups) == {:ok, Enum.sort(a_groups)}
    assert announce(b, b_groups) == {:ok, ~w(b01 b02 b03 b04)}
    expected = "6 tool groups over the cap of 64 were left out: b05, b06, b07, b08, b09, b10"
    assert notice() == expected
    assert put_tools(b, "b04", {:ok, [entry("b04__one")]}) == :ok
    assert turn_text(session) == "b04__one"
    stop(session, ref)

    # A long left-out list gives the full count and a whole-name prefix within 2,000 bytes.
    a64 = for n <- 1..64, do: "a#{n}"
    groups = for n <- 1..10_000, do: pad("b", n, 5)
    text = overflow_notice(two_core, a64, groups)
    assert text =~ "10000 tool groups over the cap of 64 were left out: b00001, b00002"
    assert byte_size(text) <= 2_000 and String.valid?(text)
    listed = listed_names(text)
    assert listed == Enum.take(groups, length(listed))
    assert byte_size(text) + byte_size(", b00000") > 2_000

    # A left-out name that does not fit whole is omitted; one ending at 2,000 bytes stays.
    long = for n <- 1..29, do: pad("j", n, 2) <> String.duplicate("x", 61)
    mixed = long ++ ["j99" <> String.duplicate("y", 31), "k" <> String.duplicate("z", 63)]
    omitted = overflow_notice(two_core, ["k" | for(n <- 1..63, do: "a#{n}")], mixed)
    assert Enum.all?(listed_names(omitted), &(&1 in mixed))

    head = "30 tool groups over the cap of 64 were left out: "
    last = "jz" <> String.duplicate("y", 2_000 - byte_size(head) - 29 * 66 - 2)
    exact = overflow_notice(two_core, a64, long ++ [last])
    assert byte_size(exact) == 2_000 and String.ends_with?(exact, ", " <> last)
  end
end
