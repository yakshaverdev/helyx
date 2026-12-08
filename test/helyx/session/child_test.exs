defmodule Helyx.Session.ChildTest do
  # The start options of a child session: `:tools` and `:parent`,
  # its link in the header, which keeps it out of the session list
  # (docs/features/agent-tool.md).
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1]
  import Helyx.Test.SessionCase, only: [start_core: 2, final_text: 1]

  alias Helyx.{Session, Store}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    %{
      core:
        start_core([Helyx.Test.Provider, Helyx.Test.Tool.Upcase, Helyx.Test.Tool.Context],
          sessions_dir: dir
        )
    }
  end

  defp parent(call_id), do: %{session_id: "parent000000", call_id: call_id}

  defp start(core, dir, opts),
    do: Session.start(core, [model: "test/tools", cwd: dir, sessions_dir: dir] ++ opts)

  defp tool_names(session) do
    {:ok, _snapshot, _ref} = Session.subscribe(session)
    :ok = Session.prompt(session, "names")
    final_text(collect_until(:turn_end))
  end

  test "a session gets only the tools that `:tools` names", %{core: core, tmp_dir: dir} do
    {:ok, all} = start(core, dir, [])
    assert tool_names(all) == "context,upcase"

    {:ok, child} = start(core, dir, tools: ["upcase", "no such tool"])
    assert tool_names(child) == "upcase"
    {:ok, other} = start(core, dir, tools: ["context"])
    assert tool_names(other) == "context"
  end

  test "a bad tool list starts nothing", %{core: core, tmp_dir: dir} do
    for bad <- ["upcase", [:upcase], ["upcase" | "context"], %{}] do
      assert start(core, dir, tools: bad) == {:error, :invalid_tools}
    end

    assert {:ok, []} = Store.list_sessions(Helyx.Core.store(core))
  end

  test "the session row links the parent; the list and the newest pick leave the child out", %{
    core: core,
    tmp_dir: dir
  } do
    {:ok, top} = start(core, dir, [])
    tool_names(top)
    {:ok, child} = start(core, dir, parent: parent("call_1"))
    tool_names(child)

    store = Helyx.Core.store(core)
    assert {:ok, meta} = Store.find(store, child.id)
    assert meta.parent == %{session_id: "parent000000", call_id: "call_1"}
    assert {:ok, [summary], nil} = Store.list_saved(store, :all, 50)
    assert summary.id == top.id
    assert {:ok, picked_id, _cwd} = Store.pick(store, dir, [])
    assert picked_id == top.id
  end

  test "a child has the id of its link and is excluded from newest pick", %{
    core: core,
    tmp_dir: dir
  } do
    {:ok, top} = start(core, dir, [])
    tool_names(top)
    {:ok, child} = start(core, dir, parent: %{session_id: top.id, call_id: "c1"})
    tool_names(child)

    store = Helyx.Core.store(core)
    assert child.id == Helyx.Sessions.child_id(top.id, "c1")
    # The rule of the codec note in docs/features/wire-protocol.md.
    assert Helyx.Sessions.child_id("parent000000", "call_1") == "cq72viQEpSGW"
    assert {:ok, %{id: id}} = Store.find(store, child.id)
    assert id == child.id
    assert {:ok, picked_id, _cwd} = Store.pick(store, dir, [])
    assert picked_id == top.id
  end

  test "a second child of one link, in any folder, starts nothing and keeps the first session", %{
    core: core,
    tmp_dir: dir
  } do
    link = parent("c1")
    {:ok, first} = start(core, dir, parent: link)
    tool_names(first)
    :ok = Helyx.Sessions.stop(first)
    store = Helyx.Core.store(core)
    {:ok, before} = Store.list_entries(store, session_id: first.id)

    assert {:error, {:create_failed, :eexist}} = start(core, dir, parent: link)
    other = Path.join(dir, "other")
    File.mkdir_p!(other)
    opts = [model: "test/tools", cwd: other, sessions_dir: dir, parent: link]
    assert {:error, {:create_failed, :eexist}} = Session.start(core, opts)
    assert {:ok, ^before} = Store.list_entries(store, session_id: first.id)
    assert {:ok, %{id: id}} = Store.find(store, first.id)
    assert id == first.id
  end

  test "a second child of one link while the first runs, or at once, gets eexist and no attach",
       %{
         core: core,
         tmp_dir: dir
       } do
    {:ok, first} = start(core, dir, parent: parent("c1"))
    assert start(core, dir, parent: parent("c1")) == {:error, {:create_failed, :eexist}}
    assert Session.pid(first) != nil

    # In memory too, where no file is created.
    opts = [model: "test/tools", cwd: dir, parent: parent("c2")]
    results = Task.await_many(for _ <- 1..4, do: Task.async(fn -> Session.start(core, opts) end))
    assert [{:ok, _}] = Enum.filter(results, &match?({:ok, _}, &1))
    assert Enum.count(results, &(&1 == {:error, {:create_failed, :eexist}})) == 3
  end

  test "the parent call id has 1 to 256 bytes of UTF-8", %{core: core, tmp_dir: dir} do
    for ok <- [String.duplicate("a", 256), String.duplicate("é", 128), "a"] do
      assert {:ok, _} = start(core, dir, parent: parent(ok))
    end

    for bad <- [String.duplicate("a", 257), String.duplicate("é", 128) <> "a", "", <<0xFF>>, 1] do
      assert start(core, dir, parent: parent(bad)) == {:error, :invalid_parent}
    end
  end

  test "a bad parent link starts nothing", %{core: core, tmp_dir: dir} do
    for bad <- [
          %{session_id: "short", call_id: "c"},
          %{session_id: nil, call_id: "c"},
          Map.put(parent("c"), :extra, 1),
          %{"session_id" => "parent000000", "call_id" => "c"},
          "parent000000"
        ] do
      assert start(core, dir, parent: bad) == {:error, :invalid_parent}
    end

    assert {:ok, []} = Store.list_sessions(Helyx.Core.store(core))
  end
end
