defmodule Helyx.Session.ChildTest do
  # The start options of a child session: `:tools` and `:parent`,
  # its link in the header, which keeps it out of the session list
  # (docs/features/agent-tool.md).
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1]
  import Helyx.Test.SessionCase, only: [final_text: 1, start_core: 2]

  alias Helyx.{Core, Session, Sessions, Store}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    plugins = [Helyx.Test.Provider, Helyx.Test.Tool.Upcase, Helyx.Test.Tool.Context]
    %{core: start_core(plugins, sessions_dir: dir)}
  end

  defp parent(call_id), do: %{session_id: "parent000000", call_id: call_id}

  defp start(core, dir, opts \\ []),
    do: Session.start(core, [model: "test/tools", cwd: dir, sessions_dir: dir] ++ opts)

  defp tool_names(session) do
    {:ok, _snapshot, ref} = Session.subscribe(session)
    :ok = Session.prompt(session, "names")
    text = final_text(collect_until(:turn_end))
    Process.demonitor(ref, [:flush])
    text
  end

  test "validates :tools/:parent and filters session tools", %{core: core, tmp_dir: dir} do
    for bad <- ["upcase", [:upcase], ["upcase" | "context"], %{}] do
      got = start(core, dir, tools: bad)
      assert got == {:error, :invalid_tools}, "tools=#{inspect(bad)}, got: #{inspect(got)}"
    end

    for bad <- [
          %{session_id: "short", call_id: "c"},
          %{session_id: nil, call_id: "c"},
          Map.put(parent("c"), :extra, 1),
          %{"session_id" => "parent000000", "call_id" => "c"},
          "parent000000",
          parent(String.duplicate("a", 257)),
          parent(String.duplicate("é", 128) <> "a"),
          parent(""),
          parent(<<0xFF>>),
          parent(1)
        ] do
      got = start(core, dir, parent: bad)
      assert got == {:error, :invalid_parent}, "parent=#{inspect(bad)}, got: #{inspect(got)}"
    end

    assert {:ok, []} = Helyx.DB.all(Core.store(core), "SELECT id FROM sessions")

    for {opts, expected} <- [
          {[], "context,upcase"},
          {[tools: ["upcase", "no such tool"]], "upcase"},
          {[tools: ["context"]], "context"}
        ] do
      {:ok, session} = start(core, dir, opts)
      got = tool_names(session)
      assert got == expected, "opts=#{inspect(opts)}, got: #{inspect(got)}"
    end

    for ok <- [String.duplicate("a", 256), String.duplicate("é", 128), "a"] do
      assert {:ok, _} = start(core, dir, parent: parent(ok))
    end
  end

  test "child links parent, gets child_id, hides from list/pick", %{core: core, tmp_dir: dir} do
    {:ok, %{id: top_id} = top} = start(core, dir)
    tool_names(top)
    link = %{session_id: top_id, call_id: "c1"}
    {:ok, %{id: child_id} = child} = start(core, dir, parent: link)
    tool_names(child)

    store = Core.store(core)
    assert child_id == Sessions.child_id(top_id, "c1")
    # The rule of the codec note in docs/features/wire-protocol.md.
    assert Sessions.child_id("parent000000", "call_1") == "cq72viQEpSGW"
    assert {:ok, %{id: ^child_id, parent: ^link}} = Store.find(store, child_id)
    assert {:ok, [%{id: ^top_id}], nil} = Store.list_saved(store, :all, 50)
    assert {:ok, ^top_id, _cwd} = Store.pick(store, dir, [])
  end

  test "duplicate child link gets eexist live/stopped/concurrent", %{core: core, tmp_dir: dir} do
    link = parent("c1")
    {:ok, %{id: first_id} = first} = start(core, dir, parent: link)
    tool_names(first)
    assert start(core, dir, parent: link) == {:error, {:create_failed, :eexist}}
    assert Session.pid(first) != nil

    :ok = Sessions.stop(first)
    store = Core.store(core)
    {:ok, before} = Store.list_entries(store, session_id: first_id)
    other = Path.join(dir, "other")
    File.mkdir_p!(other)
    assert start(core, dir, parent: link) == {:error, {:create_failed, :eexist}}
    other_opts = [model: "test/tools", cwd: other, sessions_dir: dir, parent: link]
    assert Session.start(core, other_opts) == {:error, {:create_failed, :eexist}}
    assert {:ok, ^before} = Store.list_entries(store, session_id: first_id)
    assert {:ok, %{id: ^first_id}} = Store.find(store, first_id)

    # In memory too, where no file is created.
    opts = [model: "test/tools", cwd: dir, parent: parent("c2")]
    results = Task.await_many(for _ <- 1..4, do: Task.async(fn -> Session.start(core, opts) end))
    assert [{:ok, _}] = Enum.filter(results, &match?({:ok, _}, &1))
    assert Enum.count(results, &(&1 == {:error, {:create_failed, :eexist}})) == 3
  end
end
