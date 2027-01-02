defmodule Helyx.Session.ApprovalsTest do
  # Harness tool approvals through the `before_tool` hook chain: providers
  # request `{:approval, approval_id, call_id}` and the session answers
  # `{:approval, turn_id, approval_id, decision}`.
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [of_type: 2, snapshot: 1, wait_ms: 0, wait_until: 1]
  import Helyx.Test.SessionCase, only: [start_core: 2, stop_session: 2]

  alias Helyx.Event
  alias Helyx.Message.ToolCall
  alias Helyx.Session
  alias Helyx.Test.Connected
  alias Helyx.Test.Hook

  # The margin of a wait for a message that must not come: a hook that ran
  # would report within this time even on a loaded machine.
  @load_ms 300

  @call %ToolCall{id: "i1", name: "fileChange", arguments: %{"changes" => ["a.txt"]}}
  @upcase %ToolCall{id: "c1", name: "upcase", arguments: %{"text" => "hi"}}

  # The controller of `Helyx.Test.Connected` and the test name of the
  # hooks are two names, so two proxies forward to the test process.
  defp core(hooks, tools \\ [], opts \\ []) do
    core = start_core([Connected | tools ++ hooks], opts)
    test = self()

    for name <- [Hook.test_name(core), Connected.controller(core)] do
      Process.register(spawn_link(fn -> forward(test) end), name)
    end

    core
  end

  defp forward(pid) do
    receive do: (msg -> send(pid, msg))
    forward(pid)
  end

  # A session of the model "hang" in its first turn: the session, the
  # provider process, the turn id, and the subscribe monitor ref.
  defp turn(core, opts \\ []) do
    {:ok, session} = Session.start(core, [model: "conn/hang"] ++ opts)
    {:ok, _snapshot, ref} = Session.subscribe(session, answers: true)
    :ok = Session.prompt(session, "go")
    assert_receive {:conn, :turn, pid, {:turn, turn_id, _context}}
    {session, pid, turn_id, ref}
  end

  defp close_turn(session, ref) do
    Process.demonitor(ref, [:flush])
    stop_session(session, &GenServer.stop/1)
  end

  defp events(pid, turn_id, list),
    do: send(pid, {:batch, Enum.map(list, &{:event, turn_id, &1})})

  defp upcase_call(id), do: %{@upcase | id: id}
  defp upcase_req(id), do: {:tool_request, id, "upcase", %{"text" => "hi"}}
  defp script(core, fun), do: Hook.script(core, Hook.A, :before_tool, fun)
  defp queued?(pid, fun), do: Enum.any?(elem(Process.info(pid, :messages), 1), fun)

  # The first request of `kinds` that the provider process `pid` reported.
  defp next_request(pid, kinds) do
    kinds = Map.from_keys(kinds, true)

    receive do
      {:conn, kind, ^pid, request} when is_map_key(kinds, kind) -> request
    after
      wait_ms() -> flunk("no request of #{inspect(Map.keys(kinds))}")
    end
  end

  defp send_approval(pid, turn_id, id, call_id) do
    events(pid, turn_id, [{:approval, id, call_id}])
    assert {:approval, ^turn_id, ^id, decision} = next_request(pid, [:approval])
    decision
  end

  defp deny_no_call(pid, turn_id, id, call_id) do
    assert {:deny, reason} = send_approval(pid, turn_id, id, call_id)
    assert reason =~ "no open call", "#{call_id}: unexpected deny #{inspect(reason)}"
  end

  defp tool_reply(pid, turn_id, id) do
    assert {:tool_result, ^turn_id, ^id, _, result} = next_request(pid, [:tool_result])
    result
  end

  defp collect_until(%Session{id: sid}, type), do: collect(sid, type, [])

  defp collect(sid, type, acc) do
    receive do
      {:helyx_event, %Event{session_id: ^sid, type: ^type} = ev} -> Enum.reverse([ev | acc])
      {:helyx_event, %Event{session_id: ^sid} = ev} -> collect(sid, type, [ev | acc])
    after
      wait_ms() -> flunk("timed out waiting for #{type}; got #{inspect(Enum.reverse(acc))}")
    end
  end

  # A hook that reports the call it decides and blocks.
  defp blocking(core, test) do
    script(core, fn %{tool: tool} ->
      send(test, {:deciding, tool})
      Process.sleep(:infinity)
    end)
  end

  # A hook that reports its pid and allows the call at `:go`.
  defp gated(core, test) do
    script(core, fn _ ->
      send(test, {:deciding, self()})
      receive do: (:go -> :allow)
    end)
  end

  @tag :tmp_dir
  test "allow chain: hook entries, closed-message calls, and Hook.ask/1 vs Tool.ask/1",
       %{tmp_dir: dir} do
    core = core([Hook.A, Hook.B], [], sessions_dir: dir)
    Hook.script(core, Hook.B, :before_tool, fn _ -> {:allow, "fine"} end)
    {session, pid, turn_id, _ref} = turn(core, sessions_dir: dir)
    events(pid, turn_id, [{:tool_call, @call}])
    assert send_approval(pid, turn_id, "0", "i1") == :allow
    assert_receive {:hook, Hook.A, :before_tool, input}
    assert_receive {:hook, Hook.B, :before_tool, _input}
    assert %{tool: "fileChange", call_id: "i1", turn_id: ^turn_id, provider: "conn"} = input
    assert input.arguments == %{"changes" => ["a.txt"]}

    {:ok, {:ok, rows}} = Helyx.Store.with_db(dir, &Helyx.Store.list_entries/1)
    entries = for %{type: "hook", payload: entry} <- rows, do: entry
    assert [first, second] = entries
    assert %{"hook" => "Helyx.Test.Hook.A", "answer" => "allow", "tool" => "fileChange"} = first
    assert %{"hook" => "Helyx.Test.Hook.B", "answer" => "allow", "reason" => "fine"} = second
    assert first["arguments"] == ~s({"changes":["a.txt"]}) and first["call_id"] == "i1"
    refute Map.has_key?(second, "tool")

    # A call of a closed message of the turn with no result is open: its chain runs.
    events(pid, turn_id, [{:tool_call, %{@call | id: "i2"}}, {:message_end, :tool_use, nil}])
    assert send_approval(pid, turn_id, "1", "i2") == :allow
    assert_receive {:hook, Hook.A, :before_tool, %{call_id: "i2", provider: "conn"}}

    # A hook Task of the chain may ask via Hook.ask/1; Tool.ask/1 gets :not_running
    # because the chain Task itself has no call record.
    test = self()

    script(core, fn _ ->
      send(test, {:tool_ask, Helyx.Tool.ask(%{"q" => 1})})
      {:ok, %{"ok" => ok}} = Helyx.Hook.ask(%{"allow?" => true})
      if ok, do: {:allow, "the user said yes"}, else: {:deny, "the user said no"}
    end)

    events(pid, turn_id, [{:tool_call, %{@call | id: "i3"}}, {:approval, "2", "i3"}])
    assert_receive {:tool_ask, {:error, :not_running}}

    assert [%{ask_id: id, call_id: "i3", tool: "fileChange"}] =
             of_type(collect_until(session, :ask), :ask)

    assert Session.answer(session, id, %{"ok" => true}) == :ok
    assert {:approval, ^turn_id, "2", :allow} = next_request(pid, [:approval])

    # :pass observers cannot approve a provider-owned tool call on their own, and write no entries;
    # pairing :pass with an explicit :allow in either order approves and records the deciding hook.
    Hook.script(core, Hook.A, :before_tool, fn _ -> :pass end)
    Hook.script(core, Hook.B, :before_tool, fn _ -> :pass end)
    events(pid, turn_id, [{:tool_call, %{@call | id: "i4"}}])
    assert {:deny, pass_reason} = send_approval(pid, turn_id, "3", "i4")
    assert pass_reason =~ "no before_tool hook decided"

    {:ok, {:ok, rows_after_pass}} = Helyx.Store.with_db(dir, &Helyx.Store.list_entries/1)
    assert [] == for(%{type: "hook", payload: %{"call_id" => "i4"}} <- rows_after_pass, do: :hit)

    Hook.script(core, Hook.B, :before_tool, fn _ -> {:allow, "approved"} end)
    assert send_approval(pid, turn_id, "4", "i4") == :allow

    {:ok, {:ok, rows_after_allow}} = Helyx.Store.with_db(dir, &Helyx.Store.list_entries/1)

    assert [
             %{
               "hook" => "Helyx.Test.Hook.B",
               "answer" => "allow",
               "reason" => "approved",
               "tool" => "fileChange"
             }
           ] = for(%{type: "hook", payload: %{"call_id" => "i4"} = e} <- rows_after_allow, do: e)

    Hook.script(core, Hook.A, :before_tool, fn _ -> :allow end)
    Hook.script(core, Hook.B, :before_tool, fn _ -> :pass end)
    assert send_approval(pid, turn_id, "5", "i4") == :allow
  end

  test "denies missing calls, hook denials, crashes, over-limit reasons, and non-current turns" do
    core = core([Hook.A, Hook.B])
    {session, pid, turn_id, _ref} = turn(core)
    # No open call: denied at once, no hook runs.
    deny_no_call(pid, turn_id, "u0", "nope")
    refute_receive {:hook, Hook.A, :before_tool, _}, @load_ms

    # Deny wins (Hook.B does not run), failed hook denies, over-limit reason is cut validly.
    events(pid, turn_id, [{:tool_call, @call}])
    script(core, fn %{call_id: id} -> {:deny, "no #{id}"} end)
    expected = {:deny, "the hook Helyx.Test.Hook.A denied the call: no i1"}
    assert send_approval(pid, turn_id, "0", "i1") == expected
    assert_receive {:hook, Hook.A, :before_tool, _}
    refute_received {:hook, Hook.B, :before_tool, _}

    script(core, fn _ -> raise "boom" end)
    assert {:deny, reason} = send_approval(pid, turn_id, "1", "i1")
    assert reason =~ "the hook Helyx.Test.Hook.A failed:"
    assert_receive {:hook, Hook.A, :before_tool, _}

    script(core, fn _ -> {:deny, String.duplicate("é", 40_000)} end)
    assert {:deny, reason} = send_approval(pid, turn_id, "2", "i1")
    assert byte_size(reason) <= Helyx.Message.max_result_bytes() and String.valid?(reason)
    assert reason =~ "the hook Helyx.Test.Hook.A denied the call: é"
    assert_receive {:hook, Hook.A, :before_tool, _}

    # A request of a turn that is not current is denied without running hooks.
    send(pid, {:finish, turn_id})
    collect_until(session, :turn_end)
    assert {:deny, _reason} = send_approval(pid, turn_id, "3", "i1")
    refute_receive {:hook, Hook.A, :before_tool, _}, @load_ms
    assert is_map(snapshot(session))
  end

  test "pending call denies second request; duplicate id fails turn without denying provider" do
    core = core([Hook.A])
    blocking(core, self())
    {session, pid, turn_id, _ref} = turn(core)
    events(pid, turn_id, [{:tool_call, @call}, {:approval, "0", "i1"}])
    assert_receive {:deciding, "fileChange"}
    assert {:deny, reason} = send_approval(pid, turn_id, "1", "i1")
    assert reason =~ "pending approval request"

    # The session stops the provider process (a pending approval id), and
    # the end of the turn denies no request to it: a send trace of the
    # session shows what it sends.
    spid = Session.pid(session)
    1 = :erlang.trace(spid, true, [:send])
    events(pid, turn_id, [{:approval, "0", "i1"}])
    turn_end = List.last(collect_until(session, :turn_end))
    assert %{data: %{outcome: :error, error: error}} = turn_end
    assert error =~ "approval"
    # The trace works: the session's events to this process are traced.
    assert_receive {:trace, ^spid, :send, {:helyx_event, %{type: :turn_end}}, _to}
    # A send to the dead provider process is traced as `send_to_non_existing_process`.
    refute_receive {:trace, ^spid, :send_to_non_existing_process,
                    {:provider_request, _, _, {:approval, _, _, _}}, _},
                   @load_ms

    refute_received {:trace, ^spid, :send, {:provider_request, _, _, {:approval, _, _, _}}, _}
    :erlang.trace(spid, false, [:send])
  end

  test "abort denies pending approvals, sends aborted tool results, then interrupts" do
    core = core([Hook.A], [Helyx.Test.Tool.Upcase])
    blocking(core, self())

    for with_tool? <- [false, true] do
      {session, pid, turn_id, ref} = turn(core)

      if with_tool? do
        events(pid, turn_id, [{:tool_call, @upcase}, upcase_req("c1")])
        assert_receive {:deciding, "upcase"}
      end

      events(pid, turn_id, [{:tool_call, @call}, {:approval, "0", "i1"}])
      assert_receive {:deciding, "fileChange"}
      :ok = Session.abort(session)

      kinds = [:approval, :tool_result, :interrupt]
      assert {:approval, ^turn_id, "0", {:deny, _reason}} = next_request(pid, kinds)

      if with_tool?,
        do:
          assert(
            {:tool_result, ^turn_id, "c1", _, {:error, "aborted"}} = next_request(pid, kinds)
          )

      assert {:interrupt, ^turn_id} = next_request(pid, kinds)
      assert %{data: %{outcome: :aborted}} = List.last(collect_until(session, :turn_end))
      # The chain was killed: no second answer.
      refute_receive {:conn, :approval, ^pid, _}, @load_ms
      close_turn(session, ref)
    end
  end

  test "ending a turn denies pending requests, cancels held handles, and drops late decisions" do
    core = core([Hook.A])
    test = self()

    script(core, fn _ ->
      :ok = Helyx.Tool.hold({test, :handle})
      send(test, {:deciding, "fileChange"})
      Process.sleep(:infinity)
    end)

    {session, pid, turn_id, _ref} = turn(core)
    events(pid, turn_id, [{:tool_call, @call}, {:approval, "0", "i1"}])
    assert_receive {:deciding, "fileChange"}
    send(pid, {:finish, turn_id})
    assert {:approval, ^turn_id, "0", {:deny, reason}} = next_request(pid, [:approval])
    assert reason =~ "the turn ended"
    assert_receive {:released, Hook.A, [{_test, :handle}], :cancel}
    assert %{data: %{outcome: :done}} = List.last(collect_until(session, :turn_end))
    refute_receive {:conn, :approval, ^pid, _}, @load_ms

    # A decision that arrives after its turn ended is dropped: the request gets one answer.
    gated(core, self())
    :ok = Session.prompt(session, "go")
    assert_receive {:conn, :turn, ^pid, {:turn, turn_id2, _context}}
    events(pid, turn_id2, [{:tool_call, @call}, {:approval, "1", "i1"}])
    assert_receive {:deciding, hook}
    # The session takes the end of the turn before the decision.
    spid = Session.pid(session)
    :ok = :sys.suspend(spid)
    send(pid, {:finish, turn_id2})
    wait_until(fn -> queued?(spid, &match?({:stream_end, ^turn_id2, _}, &1)) end)
    send(hook, :go)
    wait_until(fn -> queued?(spid, &match?({_ref, {:answer, :allow}}, &1)) end)
    :ok = :sys.resume(spid)
    assert {:approval, ^turn_id2, "1", {:deny, _reason}} = next_request(pid, [:approval])
    refute_receive {:conn, :approval, ^pid, _}, @load_ms
  end

  @tag :capture_log
  test "a crash of the chain Task is a deny" do
    core = core([Hook.A])
    test = self()

    script(core, fn _ ->
      send(test, {:session_pid, Process.get(:helyx_session)})
      Process.sleep(:infinity)
    end)

    {_session, pid, turn_id, _ref} = turn(core)
    events(pid, turn_id, [{:tool_call, @call}, {:approval, "0", "i1"}])
    assert_receive {:session_pid, session_pid}

    [chain] =
      for {_ref, %{task: task, kind: {:approval, "i1"}}} <- :sys.get_state(session_pid).runs.tasks,
          do: task.pid

    Process.exit(chain, :crash)
    assert {:approval, ^turn_id, "0", {:deny, reason}} = next_request(pid, [:approval])
    assert reason =~ "the approval chain crashed"
  end

  # Ownership of a call id between Helyx tools and native provider tools.
  describe "the owner of a call id" do
    defp setup_provider_owned(:pending, core, pid, turn_id) do
      blocking(core, self())
      events(pid, turn_id, [{:tool_call, @upcase}, {:approval, "0", "c1"}])
      assert_receive {:deciding, "upcase"}
      upcase_req("c1")
    end

    defp setup_provider_owned(:waiting, core, pid, turn_id) do
      blocking(core, self())
      events(pid, turn_id, for(n <- 1..9, do: {:tool_call, %{@call | id: "i#{n}"}}))
      events(pid, turn_id, for(n <- 1..9, do: {:approval, "#{n}", "i#{n}"}))
      for _ <- 1..8, do: assert_receive({:deciding, "fileChange"})
      {:tool_request, "i9", "fileChange", %{}}
    end

    defp setup_provider_owned(kind, core, pid, turn_id) do
      if kind != :no_hook, do: script(core, fn _ -> :allow end)
      calls = if kind == :duplicate, do: [@call, @call], else: [@call]
      events(pid, turn_id, Enum.map(calls, &{:tool_call, &1}))
      reply = send_approval(pid, turn_id, "0", "i1")

      if kind == :no_hook do
        assert {:deny, reason} = reply
        assert reason =~ "no before_tool hook"
      else
        assert reply == :allow
      end

      if kind == :duplicate, do: events(pid, turn_id, [{:tool_result, "i1", {:ok, "done"}}])
      {:tool_request, "i1", "fileChange", %{}}
    end

    test "approvals for Helyx-owned calls are denied without running a hook" do
      core = core([Hook.A], [Helyx.Test.Tool.Upcase])
      {session, pid, turn_id, _ref} = turn(core)
      sid = session.id

      # Answered Helyx call before provider's result.
      events(pid, turn_id, [{:tool_call, @upcase}, upcase_req("c1")])
      assert tool_reply(pid, turn_id, "c1") == {:ok, "HI"}
      assert_receive {:hook, Hook.A, :before_tool, %{call_id: "c1", provider: nil}}
      deny_no_call(pid, turn_id, "a1", "c1")

      # Two calls with one id in one message: owner stays while the second is open.
      c2 = upcase_call("c2")
      events(pid, turn_id, [{:tool_call, c2}, {:tool_call, c2}, upcase_req("c2")])
      assert tool_reply(pid, turn_id, "c2") == {:ok, "HI"}
      assert_receive {:hook, Hook.A, :before_tool, %{call_id: "c2", provider: nil}}
      events(pid, turn_id, [{:tool_result, "c2", {:ok, "HI"}}])
      deny_no_call(pid, turn_id, "a2", "c2")

      # A call that opens after its tool request becomes Helyx's at the answer.
      gated(core, self())
      events(pid, turn_id, [upcase_req("c3")])
      assert_receive {:deciding, hook}
      # The session emits the update after it took the call, so the call is
      # open before the hook lets the tool run and the hands answer.
      events(pid, turn_id, [{:tool_call, upcase_call("c3")}])
      assert_receive {:helyx_event, %Event{session_id: ^sid, data: %{tool_call: %{id: "c3"}}}}
      send(hook, :go)
      assert tool_reply(pid, turn_id, "c3") == {:ok, "HI"}
      assert_receive {:hook, Hook.A, :before_tool, %{call_id: "c3", provider: nil}}
      deny_no_call(pid, turn_id, "a3", "c3")

      # Calls running or waiting in the tool queue are denied with no chain started.
      blocking(core, self())
      events(pid, turn_id, for(id <- ~w(c4 c5), do: {:tool_call, upcase_call(id)}))
      events(pid, turn_id, for(id <- ~w(c4 c5), do: upcase_req(id)))
      assert_receive {:deciding, "upcase"}
      assert_receive {:hook, Hook.A, :before_tool, %{call_id: "c4", provider: nil}}
      deny_no_call(pid, turn_id, "a4", "c4")
      deny_no_call(pid, turn_id, "a5", "c5")
      refute_receive {:hook, Hook.A, :before_tool, %{provider: "conn"}}, @load_ms
      refute_received {:deciding, _tool}
    end

    # A call with a pending approval request is one that the provider runs
    # itself: a tool request for it breaks the contract, and one call id
    # never has two chains in the hands.
    test "a tool request for a provider-owned call stops the provider and fails the turn" do
      hook_core = core([Hook.A], [Helyx.Test.Tool.Upcase])
      no_hook_core = core([])

      cases =
        Enum.map([:pending, :waiting, :answered, :duplicate], &{&1, hook_core}) ++
          [no_hook: no_hook_core]

      for {kind, target_core} <- cases do
        {session, pid, turn_id, sub_ref} = turn(target_core)
        proc_ref = Process.monitor(pid)
        events(pid, turn_id, [setup_provider_owned(kind, target_core, pid, turn_id)])
        last = List.last(collect_until(session, :turn_end))

        assert match?(%{data: %{outcome: :error}}, last),
               "#{kind}: expected error, got #{inspect(last)}"

        assert last.data.error =~ "tool_request",
               "#{kind}: expected tool_request error, got #{inspect(last.data.error)}"

        assert_receive {:DOWN, ^proc_ref, :process, ^pid, _reason}

        if kind == :pending do
          refute_receive {:deciding, _tool}, @load_ms
        end

        close_turn(session, sub_ref)
      end
    end

    test "after an approved call ends, owner drops and a later tool request runs (#369)" do
      core = core([Hook.A], [Helyx.Test.Tool.Upcase])
      call = %{@call | name: "upcase"}

      # Second case: at the aborted results of a close, the owner stays at the
      # first duplicate call and goes at the last open call of its id.
      close_aborted = [
        {:message_end, :tool_use, nil},
        {:text_delta, "next"},
        {:message_end, :end_turn, nil}
      ]

      cases = [
        {:after_result, [{:tool_call, call}], [{:tool_result, "i1", {:ok, "done"}}]},
        {:after_close_aborted, [{:tool_call, call}, {:tool_call, call}], close_aborted}
      ]

      for {label, opens, closes} <- cases do
        {session, pid, turn_id, sub_ref} = turn(core)
        events(pid, turn_id, opens)
        assert send_approval(pid, turn_id, "0", "i1") == :allow
        events(pid, turn_id, closes ++ [upcase_req("i1")])
        actual = tool_reply(pid, turn_id, "i1")
        assert actual == {:ok, "HI"}, "#{label}: expected {:ok, \"HI\"}, got #{inspect(actual)}"
        close_turn(session, sub_ref)
      end
    end
  end
end
