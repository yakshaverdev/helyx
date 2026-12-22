defmodule Helyx.Test.HubStub do
  @moduledoc false
  use GenServer

  def start_link(fun), do: GenServer.start_link(__MODULE__, fun)

  @impl true
  def init(fun), do: {:ok, fun}

  @impl true
  def handle_call({:hub, _deadline, request}, _from, fun), do: {:reply, fun.(request), fun}
end

defmodule Helyx.Hub.LoadTest do
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [snapshot: 1, wait_until: 1]

  alias Helyx.Hub.Access
  alias Helyx.Hub.Api
  alias Helyx.Session
  alias Helyx.Test.HubStub

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    core = :"core_#{System.unique_integer([:positive])}"
    opts = [name: core, plugins: [Helyx.Provider.Fake], sessions_dir: dir]
    start_supervised!({Helyx.Core, opts}, id: :core)
    %{core: core, dir: dir, auth: %{user: "ann", token: nil}}
  end

  defp session(core, mode \\ :running) do
    {:ok, session} = Helyx.Sessions.start(core, cwd: File.cwd!(), model: "fake/echo")
    :ok = Session.prompt(session, "hi")
    wait_until(fn -> snapshot(session).turn == nil end)
    if mode == :stopped, do: :ok = Helyx.Sessions.stop(session)
    session
  end

  defp arg(ctx, stub), do: %{core: ctx.core, dir: ctx.dir, hub: stub}

  defp stub(fun), do: start_supervised!(%{id: make_ref(), start: {HubStub, :start_link, [fun]}})

  defp bind_stub(on_resumed) do
    stub(fn
      {:resume, _auth, _id, _exists?, _running?} -> :ok
      {:resumed, _auth, _id, _pid} -> on_resumed.()
      :release -> :ok
    end)
  end

  defp race_resume(test, counters) do
    if :counters.get(counters, 1) == 0 do
      :counters.add(counters, 1, 1)
      send(test, {:placing, self()})

      receive do
        :placed -> {:error, :too_many_sessions}
      end
    else
      :ok
    end
  end

  test "bind failure stops self-started sessions, maps errors, and exit yields :timeout", ctx do
    stopped = session(ctx.core, :stopped)
    running = session(ctx.core)
    failed = arg(ctx, bind_stub(fn -> {:error, :failed} end))
    sid = stopped.id

    assert Access.resume(failed, ctx.auth, sid) == {:error, :failed}
    assert Session.pid(stopped) == nil

    assert Access.resume(failed, ctx.auth, running.id) == {:error, :failed}
    assert is_pid(Session.pid(running))

    assert Access.load(failed, ctx.auth, "prompt", %{"session" => sid}) == {:error, "failed"}
    assert Api.resume(failed, ctx.auth.user, sid) == {:error, :failed}
    assert Session.pid(stopped) == nil

    pid = Session.pid(running)
    assert is_pid(pid)
    boom = fn -> arg(ctx, bind_stub(fn -> exit(:boom) end)) end
    assert Access.resume(boom.(), ctx.auth, running.id) == {:error, :timeout}
    assert Session.pid(running) == pid
    assert Api.resume(boom.(), ctx.auth.user, running.id) == {:error, :timeout}
    assert Session.pid(running) == pid
  end

  test "cap refusal attaches when a concurrent loader starts the session", ctx do
    session = session(ctx.core, :stopped)
    counters = :counters.new(1, [])
    test = self()

    stub =
      stub(fn
        {:resume, _auth, _id, _exists?, _running?} -> race_resume(test, counters)
        {:resumed, _auth, _id, _pid} -> :ok
        :release -> :ok
      end)

    task = Task.async(fn -> Access.resume(arg(ctx, stub), ctx.auth, session.id) end)

    assert_receive {:placing, ^stub}
    assert {:ok, _session, :started} = Helyx.Sessions.resume(ctx.core, id: session.id)
    send(stub, :placed)

    assert {:ok, loaded} = Task.await(task)
    assert loaded.id == session.id
    assert is_pid(Session.pid(session))
  end
end
