defmodule Helyx.SessionsCapTest do
  # The cap of 64 live sessions per Core (#657, docs/features/server-management.md).
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase

  alias Helyx.{Session, Sessions}

  @moduletag :tmp_dir

  setup :start_core

  defp start_prompted!(core, model, text, opts \\ []) do
    {:ok, session} = Session.start(core, Keyword.put(opts, :model, model))
    {:ok, _, ref} = Session.subscribe(session)
    :ok = Session.prompt(session, text)
    collect_until(:turn_end)
    {session, ref}
  end

  defp stop_and_refill!(core, session, ref, model) do
    :ok = Sessions.stop(session)
    assert_receive {:DOWN, ^ref, :process, _, _}
    await(fn -> match?({:ok, _}, Session.start(core, model: model)) end, "the place to free")
  end

  test "the 64th session starts, the 65th does not, and a resume of a running one attaches", %{
    core: core,
    tmp_dir: dir
  } do
    {saved, ref} = start_prompted!(core, "test/ok", "hi", sessions_dir: dir)
    for _ <- 2..63, do: {:ok, _} = Session.start(core, model: "test/ok")
    assert length(Sessions.list_live(core)) == 63

    link = %{session_id: "parent000000", call_id: "c1"}
    {:ok, last} = Session.start(core, model: "test/ok", parent: link)
    assert length(Sessions.list_live(core)) == 64

    assert Session.start(core, model: "test/ok") == {:error, :too_many_sessions}
    assert Session.start(core, model: "test/ok", parent: link) == {:error, :too_many_sessions}
    assert {:ok, ^saved, _} = Session.resume(core, sessions_dir: dir, id: saved.id)

    stop_and_refill!(core, saved, ref, "test/ok")
    assert Session.resume(core, sessions_dir: dir, id: saved.id) == {:error, :too_many_sessions}
    assert Session.pid(last)
  end

  test "the cap counts sessions only: no sync worker of a Memory plugin takes a place" do
    core = start_core([Helyx.Test.MemoryProvider, Helyx.Test.Memory])
    Process.register(self(), Helyx.Test.Memory.controller(core))

    {draining, ref} = start_prompted!(core, "mem/echo", "sync_hang")
    assert_receive {:sync, _, _}

    for _ <- 2..64, do: {:ok, _} = Session.start(core, model: "mem/echo")
    assert Session.start(core, model: "mem/echo") == {:error, :too_many_sessions}

    stop_and_refill!(core, draining, ref, "mem/echo")
    assert length(Sessions.list_live(core)) == 64
    assert DynamicSupervisor.count_children(Helyx.Core.sync_supervisor(core)).active == 65

    ExUnit.CaptureLog.capture_log(fn -> stop_supervised!(core) end)
  end
end
