defmodule Helyx.Session.NestedToolCallsTest do
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]
  import Helyx.Test.SessionCase, only: [start_core: 2, stop_session: 2]

  alias Helyx.{Message, Session}
  alias Helyx.Test.Hook

  defmodule Driver do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "driver"
    @impl true
    def description, do: "runs a scripted function"
    @impl true
    def parameters, do: %{"type" => "object"}

    @impl true
    def run(_args, _cwd) do
      core = Helyx.Tool.context().core
      fun = :persistent_term.get({__MODULE__, core})
      fun.()
    end
  end

  defmodule ConcurrentDriver do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "concurrent_driver"
    @impl true
    def description, do: "concurrent tool"
    @impl true
    def parameters, do: %{"type" => "object"}
    @impl true
    def concurrent?, do: true

    @impl true
    def run(_args, _cwd) do
      ref = Helyx.Tool.start_call("upcase", %{"text" => "hi"})
      receive do: ({^ref, res} -> {:ok, inspect(res)})
    end
  end

  defmodule RecurseTool do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "recurse"
    @impl true
    def description, do: "attempts a depth-2 nested call"
    @impl true
    def parameters, do: %{"type" => "object"}

    @impl true
    def run(_args, _cwd) do
      ref = Helyx.Tool.start_call("upcase", %{"text" => "x"})
      receive do: ({^ref, res} -> {:ok, inspect(res)})
    end
  end

  defmodule HoldChild do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "hold_child"
    @impl true
    def description, do: "holds a handle and optionally blocks"
    @impl true
    def parameters, do: %{"type" => "object"}
    @impl true
    def concurrent?, do: true

    @impl true
    def run(args, _cwd) do
      test = :persistent_term.get({__MODULE__, Helyx.Tool.context().core})
      tag = args["tag"] || "h"
      :ok = Helyx.Tool.hold({test, tag, args["fail_release"] == true})
      send(test, {:child_started, tag, self()})
      if args["block"], do: Process.sleep(:infinity)
      {:ok, "held:" <> tag}
    end

    @impl true
    def release(handles, mode, _deadline) do
      Enum.flat_map(handles, fn {test, tag, fail?} ->
        send(test, {:child_released, tag, mode})
        if fail?, do: [{test, tag, true}], else: []
      end)
    end
  end

  defmodule SerialProbe do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "serial_probe"
    @impl true
    def description, do: "non-concurrent tool that records execution"
    @impl true
    def parameters, do: %{"type" => "object"}

    @impl true
    def run(args, _cwd) do
      test = :persistent_term.get({HoldChild, Helyx.Tool.context().core})
      tag = args["tag"] || "s"
      send(test, {:serial_ran, tag})
      if args["fail_release"], do: :ok = Helyx.Tool.hold({test, tag, true})
      {:ok, "ran:" <> tag}
    end

    @impl true
    def release(handles, mode, _deadline) do
      Enum.flat_map(handles, fn {test, tag, fail?} ->
        send(test, {:serial_released, tag, mode})
        if fail?, do: [{test, tag, true}], else: []
      end)
    end
  end

  defmodule BigChild do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "big_child"
    @impl true
    def description, do: "returns big payload"
    @impl true
    def parameters, do: %{"type" => "object"}

    @impl true
    def run(%{"bytes" => n}, _cwd), do: {:ok, String.duplicate("a", n)}
  end

  defp sync_call(name, args) do
    ref = Helyx.Tool.start_call(name, args)

    receive do
      {^ref, res} -> res
    end
  end

  defp setup_core(hooks \\ [], opts \\ []) do
    tools = [
      Helyx.Test.Tool.Upcase,
      Driver,
      ConcurrentDriver,
      RecurseTool,
      HoldChild,
      SerialProbe,
      BigChild
    ]

    core = start_core([Helyx.Test.Provider | tools ++ hooks], opts)
    Hook.proxy(core, self())
    :persistent_term.put({HoldChild, core}, self())
    on_exit(fn -> :persistent_term.erase({HoldChild, core}) end)
    core
  end

  defp set_driver(core, fun) do
    :persistent_term.put({Driver, core}, fun)
    on_exit(fn -> :persistent_term.erase({Driver, core}) end)
  end

  defp run_session(core, model, opts \\ []) do
    {:ok, session} = Session.start(core, [model: "test/#{model}"] ++ opts)
    {:ok, _snap, ref} = Session.subscribe(session, answers: true)
    :ok = Session.prompt(session, "go")
    {session, ref}
  end

  defp finish({session, ref}) do
    events = collect_until(:turn_end)
    Process.demonitor(ref, [:flush])
    stop_session(session, &GenServer.stop/1)
    events
  end

  defp result_text(events) do
    [%{message: m}] = of_type(events, :tool_execution_end)
    {m.is_error, Message.text(m)}
  end

  test "runs nested calls from serial root without deadlock, blocks depth-2 and concurrent roots, and caps >1 MiB" do
    core = setup_core()

    set_driver(core, fn ->
      r1 = Helyx.Tool.start_call("hold_child", %{"tag" => "a"})
      r2 = Helyx.Tool.start_call("hold_child", %{"tag" => "b"})
      a = receive do: ({^r1, res} -> res)
      b = receive do: ({^r2, res} -> res)
      up = sync_call("upcase", %{"text" => "ok"})
      rec = sync_call("recurse", %{})
      ok_big = sync_call("big_child", %{"bytes" => 100_000})
      too_big = sync_call("big_child", %{"bytes" => Helyx.Tool.max_nested_result_bytes() + 1})

      {:ok,
       inspect(%{
         a: a,
         b: b,
         up: up,
         rec: rec,
         ok_big_len: byte_size(elem(ok_big, 1)),
         too_big: too_big
       })}
    end)

    events = core |> run_session("call.driver") |> finish()
    {false, text} = result_text(events)
    assert text =~ ~s(a: {:ok, "held:a"})
    assert text =~ ~s(b: {:ok, "held:b"})
    assert text =~ ~s(up: {:ok, "OK"})
    assert text =~ "nested tool calls cannot start another nested call"
    assert text =~ "ok_big_len: 100000"
    assert text =~ "nested tool result exceeded"

    assert_receive {:child_released, "a", :deliver}
    assert_receive {:child_released, "b", :deliver}

    # Concurrent root tools cannot start nested calls.
    events2 = core |> run_session("call.concurrent_driver") |> finish()
    {false, text2} = result_text(events2)
    assert text2 =~ "only a non-concurrent tool call can start nested calls"
  end

  @tag :tmp_dir
  test "runs hooks with parent_call_id, supports nested ask, and returns :denied on deny", %{
    tmp_dir: dir
  } do
    core = setup_core([Hook.A], sessions_dir: dir)

    Hook.script(core, Hook.A, :before_tool, fn
      %{tool: "driver"} ->
        :allow

      %{tool: "upcase", arguments: %{"text" => "ask"}} ->
        case Helyx.Hook.ask(%{"q" => "allow?"}) do
          {:ok, %{"allow" => true}} -> {:allow, "user ok"}
          _ -> {:deny, "user no"}
        end

      %{tool: "upcase", arguments: %{"text" => "block"}} ->
        {:deny, "blocked"}

      _ ->
        :allow
    end)

    Hook.script(core, Hook.A, :after_tool, fn
      %{tool: "upcase", result: {:ok, text}} -> {:replace, {:ok, "HOOKED:" <> text}}
      _ -> :keep
    end)

    set_driver(core, fn ->
      r_ask = sync_call("upcase", %{"text" => "ask"})
      r_deny = sync_call("upcase", %{"text" => "block"})
      {:ok, inspect({r_ask, r_deny})}
    end)

    {session, _ref} = handle = run_session(core, "call.driver", sessions_dir: dir)
    [ask] = of_type(collect_until(:ask), :ask)
    assert ask.call_id == "c1"
    assert ask.tool == "upcase"
    assert Session.answer(session, ask.ask_id, %{"allow" => true}) == :ok

    events = finish(handle)
    {false, text} = result_text(events)

    assert text ==
             ~s({{:ok, "HOOKED:ASK"}, {:denied, "the hook Helyx.Test.Hook.A denied the call: blocked"}})

    {:ok, {:ok, rows}} = Helyx.Store.with_db(dir, &Helyx.Store.list_entries/1)
    hook_rows = for %{type: "hook", payload: p} <- rows, do: p
    assert Enum.any?(hook_rows, &(&1["tool"] == "upcase" and &1["parent_call_id"] == "c1"))
  end

  test "kills and releases orphan nested tasks deterministically, and halts queued calls on deny or release failure" do
    test_pid = self()
    core = setup_core([Hook.A])

    Hook.script(core, Hook.A, :before_tool, fn
      %{tool: "serial_probe", arguments: %{"tag" => "deny_me"}} ->
        {:deny, String.duplicate("x", Helyx.Tool.max_nested_result_bytes() + 100)}

      _ ->
        :allow
    end)

    # 1. Orphan cleanup synchronized on child_started (no fixed sleep), plus background refusal
    # while a nested call is active.
    set_driver(core, fn ->
      _ref = Helyx.Tool.start_call("hold_child", %{"tag" => "orphan", "block" => true})
      send(test_pid, {:wait_orphan, self()})

      receive do
        :proceed -> {:ok, inspect(Helyx.Tool.background())}
      end
    end)

    handle = run_session(core, "call.driver")
    assert_receive {:wait_orphan, driver_pid}
    assert_receive {:child_started, "orphan", child_pid}
    send(driver_pid, :proceed)
    {false, bg_text} = handle |> finish() |> result_text()
    assert bg_text =~ "cannot move to background while nested tool calls are active"
    assert_receive {:child_released, "orphan", :cancel}
    refute Process.alive?(child_pid)

    # 2. Denying (even with an oversized reason) cancels queued serial calls so the second never runs.
    set_driver(core, fn ->
      r1 = Helyx.Tool.start_call("serial_probe", %{"tag" => "deny_me"})
      r2 = Helyx.Tool.start_call("serial_probe", %{"tag" => "must_not_run"})
      res1 = receive do: ({^r1, res} -> res)
      res2 = receive do: ({^r2, res} -> res)
      {:ok, inspect({res1, res2})}
    end)

    events_deny = core |> run_session("call.driver") |> finish()
    {false, deny_text} = result_text(events_deny)
    assert deny_text =~ "{:denied,"
    assert deny_text =~ "cancelled after nested tool denial"
    refute_receive {:serial_ran, "must_not_run"}, 50

    # 2b. Source-bound nested call rejects mismatched source (fixed tool vs source module).
    set_driver(core, fn ->
      ref = Helyx.Tool.start_call("upcase", %{"text" => "hi"}, source: FakeOtherSource)
      res = receive do: ({^ref, res} -> res)
      {:ok, inspect(res)}
    end)

    {false, src_text} = core |> run_session("call.driver") |> finish() |> result_text()
    assert src_text =~ "tool source changed before call started"

    # 3. Failed release/3 on a serial nested call prevents queued calls from running.
    set_driver(core, fn ->
      r1 = Helyx.Tool.start_call("serial_probe", %{"tag" => "bad_rel", "fail_release" => true})
      r2 = Helyx.Tool.start_call("serial_probe", %{"tag" => "after_bad_rel"})
      res1 = receive do: ({^r1, res} -> res)
      res2 = receive do: ({^r2, res} -> res)
      {:ok, inspect({res1, res2})}
    end)

    events_rel = core |> run_session("call.driver") |> finish()
    {false, rel_text} = result_text(events_rel)
    assert_receive {:serial_ran, "bad_rel"}
    assert_receive {:serial_released, "bad_rel", :deliver}
    refute_receive {:serial_ran, "after_bad_rel"}, 50
    assert rel_text =~ "could not be released; the call was not run"
  end
end
