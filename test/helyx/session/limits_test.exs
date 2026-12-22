defmodule Helyx.Session.LimitsTest do
  # Regression tests for #1006: persisted execution limits, monotonic narrowing
  # on resume/restart, live attach/admission, queued work & hook continuation
  # recheck, turn-scoped mode consistency (increases delayed, decreases immediate),
  # and fail-closed native-tool provider enforcement.
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase, only: [start_core: 2, final_text: 1]

  alias Exqlite.Sqlite3
  alias Helyx.{Event, Message, Session, Sessions, Store}
  alias Helyx.Message.ToolCall

  @moduletag :tmp_dir

  defmodule ModeProbeTool do
    @moduledoc false
    @behaviour Helyx.Tool
    @impl true
    def name, do: "mode_probe"
    @impl true
    def description, do: "Reports permission_mode; blocks when gate is set."
    @impl true
    def parameters, do: %{"type" => "object"}

    @impl true
    def run(args, _cwd) do
      ctx = Helyx.Tool.context()
      mode = ctx.permission_mode

      if is_binary(args["gate"]) do
        send(
          Process.whereis(String.to_existing_atom(args["gate"])),
          {:probe, args["step"], mode, self(), ctx.providers}
        )

        receive do: (:continue -> :ok)
      end

      if is_binary(args["ctx_to"]) do
        send(Process.whereis(String.to_existing_atom(args["ctx_to"])), {:ctx_tools, ctx.tools})
      end

      {:ok, "#{args["step"]}=#{mode}"}
    end
  end

  defmodule TwoStepProvider do
    @moduledoc false
    use Helyx.Provider.Loop
    @impl Helyx.Provider
    def id, do: "twostep"

    @impl Helyx.Provider.Loop
    def stream(gate, %Helyx.Context{messages: messages, tools: tools}, _opts) do
      users = Enum.count(messages, &(&1.role == :user))
      results = for %Message{role: :tool_result} = m <- messages, do: Message.text(m)

      last = List.last(messages)

      case {users, results, last.role} do
        {1, [], :user} ->
          {:ok,
           [
             {:tool_call,
              %ToolCall{id: "c1", name: "mode_probe", arguments: %{"step" => "1", "gate" => gate}}},
             {:done, %{stop_reason: :tool_use, usage: nil}}
           ]}

        {_, [a], _} ->
          if pid = Process.whereis(String.to_existing_atom(gate)),
            do: send(pid, {:step2_tools, Enum.map(tools, & &1.name)})

          {:ok,
           [
             {:text_delta, a},
             {:tool_call,
              %ToolCall{
                id: "c2",
                name: "mode_probe",
                arguments: %{"step" => "2", "ctx_to" => gate}
              }},
             {:done, %{stop_reason: :tool_use, usage: nil}}
           ]}

        {_, [a, b], :tool_result} ->
          {:ok, [{:text_delta, a <> "," <> b}, {:done, %{stop_reason: :end_turn, usage: nil}}]}

        {_, [_, _], :user} ->
          {:ok,
           [
             {:tool_call, %ToolCall{id: "c3", name: "mode_probe", arguments: %{"step" => "3"}}},
             {:done, %{stop_reason: :tool_use, usage: nil}}
           ]}

        {_, [_, _, c], _} ->
          {:ok, [{:text_delta, c}, {:done, %{stop_reason: :end_turn, usage: nil}}]}
      end
    end
  end

  defmodule DefaultNativeProvider do
    @moduledoc false
    # Omits native_tools?/0: must fail closed for tool-restricted sessions.
    @behaviour Helyx.Provider
    @impl true
    def id, do: "native"
    @impl true
    def init(model, _tools, opts), do: {:ok, Helyx.Provider.Loop.new(__MODULE__, model, opts)}
    @impl true
    defdelegate request(req, from, state), to: Helyx.Provider.Loop
    @impl true
    defdelegate info(msg, state), to: Helyx.Provider.Loop

    def stream(_m, _ctx, _opts),
      do: {:ok, [{:text_delta, "native ok"}, {:done, %{stop_reason: :end_turn, usage: nil}}]}
  end

  defmodule BadNativeProvider do
    @moduledoc false
    use Helyx.Provider.Loop
    @impl Helyx.Provider
    def id, do: "badnative"
    @impl Helyx.Provider
    @dialyzer {:nowarn_function, native_tools?: 0}
    def native_tools?, do: :yes
    @impl Helyx.Provider.Loop
    def stream(_m, _ctx, _opts), do: {:ok, []}
  end

  defmodule ContinueHook do
    @moduledoc false
    @behaviour Helyx.Hook
    @impl true
    def limit(:before_settle), do: 5_000
    @impl true
    def before_settle(%{session_id: sid}) do
      case :persistent_term.get({__MODULE__, sid}, nil) do
        pid when is_pid(pid) ->
          send(pid, {:settling, self()})
          receive do: (:go -> {:continue, "auto continue"})

        nil ->
          :settle
      end
    end
  end

  defmodule BgTool do
    @moduledoc false
    @behaviour Helyx.Tool
    @impl true
    def name, do: "bg_probe"
    @impl true
    def description, do: "Starts a gated background run."
    @impl true
    def parameters, do: %{"type" => "object"}

    @impl true
    def run(%{"gate" => gate}, _cwd) do
      {:ok, %{id: _id}} = Helyx.Tool.background()
      :ok = Helyx.Tool.started("bg started")
      send(Process.whereis(String.to_existing_atom(gate)), {:bg_live, self()})
      receive do: (:finish -> {:ok, "bg done"})
    end
  end

  defmodule BgProvider do
    @moduledoc false
    use Helyx.Provider.Loop
    @impl Helyx.Provider
    def id, do: "bgprov"

    @impl Helyx.Provider.Loop
    def stream(gate, %Helyx.Context{messages: messages}, _opts) do
      case messages do
        [%Message{role: :user}] ->
          tc = %ToolCall{id: "bg1", name: "bg_probe", arguments: %{"gate" => gate}}
          {:ok, [{:tool_call, tc}, {:done, %{stop_reason: :tool_use, usage: nil}}]}

        _ ->
          {:ok, [{:text_delta, "ok"}, {:done, %{stop_reason: :end_turn, usage: nil}}]}
      end
    end
  end

  defp turn_text(session, prompt) do
    :ok = Session.prompt(session, prompt)
    final_text(collect_until(:turn_end))
  end

  test "limits survive stop, full restart, new tools/sources, unavailable excluded tools, and second resume without storing secrets",
       %{tmp_dir: dir} do
    secret = "top-secret-provider-token"
    core1 = :"core_lim1_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core,
       name: core1,
       sessions_dir: dir,
       plugins: [Helyx.Test.Provider, Helyx.Test.ProviderOther, Helyx.Test.Tool.Upcase]},
      id: :core1
    )

    # Non-UTF-8 tool names are rejected; explicit JSON nulls and duplicate keys fail closed; SQL NULL stays open.
    assert Session.start(core1, model: "test/ok", cwd: dir, sessions_dir: dir, tools: [<<255>>]) ==
             {:error, :invalid_tools}

    assert Helyx.Session.Limits.decode(nil) == {:ok, %Helyx.Session.Limits{}}
    assert Helyx.Session.Limits.decode(~s({"tools":null})) == {:error, :invalid_limits}
    assert Helyx.Session.Limits.decode(~s({"permission_mode":null})) == {:error, :invalid_limits}

    assert Helyx.Session.Limits.decode(
             ~s({"permission_mode":"supervised","permission_mode":"full_access"})
           ) == {:error, :invalid_limits}

    # JSONL import rejects explicit `"limits": null` and duplicate keys in limits.
    store = Helyx.Core.store(core1)

    for {name, header} <- [
          {"null_lim.jsonl",
           ~s({"type":"session","version":1,"cwd":"#{dir}","model":"test/ok","limits":null})},
          {"dup_lim.jsonl",
           ~s({"type":"session","version":1,"cwd":"#{dir}","model":"test/ok","limits":{"tools":["a"],"tools":["b"]}})}
        ] do
      path = Path.join(dir, name)
      File.write!(path, header <> "\n")
      assert {:error, _} = Store.import_jsonl(store, path)
    end

    {:ok, session} =
      Session.start(core1,
        model: "test/tools",
        cwd: dir,
        sessions_dir: dir,
        tools: ["upcase"],
        max_output_tokens: 7,
        providers: ["test"],
        provider_opts: [secret: secret]
      )

    {:ok, _, _} = Session.subscribe(session)
    assert turn_text(session, "one") == "upcase"
    :ok = Helyx.Core.enable_plugins(core1, [ModeProbeTool])
    assert turn_text(session, "after enable") == "upcase"
    assert Session.set_model(session, "other/x") == {:error, {:provider_not_allowed, "other"}}

    # Secrets never enter persisted session limits.
    {:ok, {:ok, [[limits_json]]}} =
      Store.with_db(dir, fn db ->
        {:ok, s} = Sqlite3.prepare(db, "SELECT limits FROM sessions WHERE id = ?1")
        :ok = Sqlite3.bind(s, [session.id])
        rows = Sqlite3.fetch_all(db, s)
        :ok = Sqlite3.release(db, s)
        rows
      end)

    refute limits_json =~ secret

    # Full restart with extra static tool, unavailable tool, and dynamic tool source.
    :ok = Sessions.stop(session)
    :ok = stop_supervised(:core1)
    core2 = :"core_lim2_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core,
       name: core2,
       sessions_dir: dir,
       plugins: [
         Helyx.Test.Provider,
         Helyx.Test.ProviderOther,
         Helyx.Test.Tool.Upcase,
         Helyx.Test.Tool.Unavailable,
         ModeProbeTool,
         Helyx.Test.Source
       ]},
      id: :core2
    )

    # Narrow on resume (tools: [], max_output_tokens: 5, :supervised); unavailable excluded tool does not block.
    {:ok, narrowed, :started} =
      Session.resume(core2,
        sessions_dir: dir,
        cwd: dir,
        id: session.id,
        tools: [],
        max_output_tokens: 5,
        permission_mode: :supervised
      )

    {:ok, snap, _} = Session.subscribe(narrowed)
    assert snap.permission_mode == :supervised
    assert turn_text(narrowed, "narrowed") == ""
    :ok = Sessions.stop(narrowed)

    # Second resume with omitted or broader options keeps the durably narrowed limits.
    {:ok, second, :started} =
      Session.resume(core2,
        sessions_dir: dir,
        cwd: dir,
        id: session.id,
        tools: ["upcase"],
        permission_mode: :full_access,
        max_output_tokens: 99
      )

    {:ok, snap2, _} = Session.subscribe(second)
    assert snap2.permission_mode == :supervised
    assert turn_text(second, "second") == ""
    :ok = Session.set_model(second, "test/limit")
    assert turn_text(second, "limit") == "5"
  end

  test "live attach, admission, queued work, and hook continuations enforce limits without altering interactive sessions",
       %{tmp_dir: dir} do
    core =
      start_core(
        [
          Helyx.Test.Provider,
          Helyx.Test.Connected,
          Helyx.Test.Tool.Upcase,
          ModeProbeTool,
          TwoStepProvider,
          ContinueHook
        ],
        sessions_dir: dir
      )

    # Repro #2: incompatible attach / prompt refused; interactive session stays full_access.
    {:ok, interactive} =
      Session.start(core,
        model: "test/ok",
        cwd: dir,
        sessions_dir: dir,
        permission_mode: :full_access
      )

    assert Session.resume(core,
             sessions_dir: dir,
             cwd: dir,
             id: interactive.id,
             permission_mode: :supervised,
             require_limits: true
           ) == {:error, :limits_exceeded}

    assert Session.resume(core, sessions_dir: dir, cwd: dir, id: interactive.id, tools: []) ==
             {:error, :limits_exceeded}

    assert Session.prompt(interactive, "unattended", limits: [permission_mode: :supervised]) ==
             {:error, :limits_exceeded}

    assert Session.prompt(interactive, "bad", limits: [unknown: 1]) == {:error, :invalid_limits}
    {:ok, snap, _} = Session.subscribe(interactive)
    assert snap.permission_mode == :full_access
    assert turn_text(interactive, "ok") == "ok"

    # Queued follow-up AND before_settle hook continuation (inheriting steer limits) drop on mode broaden.
    gate = :"q_gate_#{System.unique_integer([:positive])}"
    Process.register(self(), gate)

    {:ok, sup} =
      Session.start(core, model: "twostep/#{gate}", cwd: dir, permission_mode: :supervised)

    :persistent_term.put({ContinueHook, sup.id}, self())
    on_exit(fn -> :persistent_term.erase({ContinueHook, sup.id}) end)
    {:ok, _, _} = Session.subscribe(sup)
    :ok = Session.prompt(sup, "t1", limits: [providers: ["twostep"]], grant: "tok_hook")
    assert_receive {:probe, "1", :supervised, tool_pid, ["twostep"]}
    :ok = Session.steer(sup, "sup steer", limits: [permission_mode: :supervised])
    :ok = Session.follow_up(sup, "queued follow-up", limits: [permission_mode: :supervised])
    send(tool_pid, :continue)

    assert_receive {:settling, hook_pid}
    :ok = Session.set_mode(sup, permission_mode: :full_access)
    send(hook_pid, :go)

    assert final_text(collect_until(:turn_end)) == "1=supervised,2=supervised"
    assert_receive {:helyx_event, %Event{type: :queue_dropped, data: %{messages: [d1]}}}
    assert_receive {:helyx_event, %Event{type: :queue_dropped, data: %{messages: [d2]}}}

    assert Enum.sort([Message.text(d1), Message.text(d2)]) == [
             "auto continue",
             "queued follow-up"
           ]

    refute_receive {:helyx_event, %Event{type: :turn_start}}, 100

    # Revoking a grant during `before_settle` stops the hook continuation from starting.
    {:ok, s_hook} =
      Session.start(core, model: "twostep/#{gate}", cwd: dir, permission_mode: :supervised)

    :persistent_term.put({ContinueHook, s_hook.id}, self())
    on_exit(fn -> :persistent_term.erase({ContinueHook, s_hook.id}) end)
    {:ok, _, _} = Session.subscribe(s_hook)
    :ok = Session.prompt(s_hook, "t1", grant: "tok_settle")
    assert_receive {:probe, "1", :supervised, tp, nil}
    send(tp, :continue)
    assert_receive {:settling, sh_pid}
    :ok = Sessions.revoke_grant(core, "tok_settle")
    send(sh_pid, :go)
    assert final_text(collect_until(:turn_end)) == "1=supervised,2=supervised"
    refute_receive {:helyx_event, %Event{type: :turn_start}}, 100

    # Aborted pending steers do not leak entries, and revoked pending steers do not requeue on :rejected.
    msg = Message.user("s", %{kind: :user, id: nil}, nil)
    {:ok, lim} = Helyx.Session.Limits.parse(permission_mode: :supervised)
    q = Helyx.Session.Queue.put_work(%Helyx.Session.Queue{}, msg, lim, MapSet.new(["g"]))
    ref1 = make_ref()
    q = Helyx.Session.Queue.sent(q, ref1, "s1", msg)
    {q_aborted, _} = Helyx.Session.Queue.end_turn(q, "t1", false)
    assert q_aborted.limits == %{} and q_aborted.grants == %{}

    {q_ended, _} = Helyx.Session.Queue.end_turn(q, "t1", true)
    {q_rev, _eff, [], []} = Helyx.Session.Queue.revoke_grants(q_ended, MapSet.new(["g"]))
    {q_rej, _} = Helyx.Session.Queue.answer(q_rev, ref1, :rejected, false)
    assert q_rej.steers == [] and q_rej.limits == %{} and q_rej.grants == %{}

    # Revoked pending steer aborts if provider accepts or takes it in same turn, does not abort next turn;
    # accepted steer frees capacity on revoke; sent_grants exposes pending steer grants before revoke.
    assert Helyx.Session.Queue.sent_grants(q) == MapSet.new(["g"])
    {q_pend_rev, [], [], []} = Helyx.Session.Queue.revoke_grants(q, MapSet.new(["g"]))
    assert {_, [:abort_revoked]} = Helyx.Session.Queue.answer(q_pend_rev, ref1, :ok, true)
    assert {_, [:abort_revoked]} = Helyx.Session.Queue.take(q_pend_rev, "s1")
    {q_next, _} = Helyx.Session.Queue.end_turn(q_pend_rev, "t1", true)
    assert {_, []} = Helyx.Session.Queue.answer(q_next, ref1, :ok, true)
    {q_acc, []} = Helyx.Session.Queue.answer(q, ref1, :ok, true)
    {q_acc_rev, [], [], []} = Helyx.Session.Queue.revoke_grants(q_acc, MapSet.new(["g"]))
    assert q_acc_rev.sent == []

    # provider_down AND late :rejected on a returned :resolved background end preserve limits & grants.
    end_msg = Message.user("bg end", %{kind: :background, id: "bg_ret"}, nil)
    end_ref = make_ref()
    q_end = Helyx.Session.Queue.put_work(%Helyx.Session.Queue{}, end_msg, lim, MapSet.new(["g"]))
    q_end = Helyx.Session.Queue.sent(q_end, end_ref, "e1", {:end, end_msg})
    {q_down, _} = Helyx.Session.Queue.provider_down(q_end, true)
    assert Helyx.Session.Queue.limit_for(q_down, end_msg) == lim
    assert Helyx.Session.Queue.grants_for(q_down, end_msg) == MapSet.new(["g"])

    {q_ab, _} = Helyx.Session.Queue.end_turn(q_end, "t1", false)
    {q_late, []} = Helyx.Session.Queue.answer(q_ab, end_ref, :rejected, false)
    assert Helyx.Session.Queue.limit_for(q_late, end_msg) == lim
    assert Helyx.Session.Queue.grants_for(q_late, end_msg) == MapSet.new(["g"])

    # Mid-turn plugin enable cannot broaden an active turn's work_limits.tools.
    ref_core = start_core([TwoStepProvider, ModeProbeTool], [])

    {:ok, ref_s} =
      Session.start(ref_core,
        model: "twostep/#{gate}",
        tools: ["mode_probe", "upcase"]
      )

    {:ok, _, _} = Session.subscribe(ref_s)
    :ok = Session.prompt(ref_s, "t1", limits: [tools: ["mode_probe"]])
    assert_receive {:probe, "1", :full_access, ref_tp, nil}
    :ok = Helyx.Core.enable_plugins(ref_core, [Helyx.Test.Tool.Upcase])
    send(ref_tp, :continue)
    assert_receive {:step2_tools, ["mode_probe"]}
    assert_receive {:ctx_tools, ["mode_probe"]}
    assert final_text(collect_until(:turn_end)) == "1=full_access,2=full_access"

    # Revoking grant A aborts A's running turn while keeping grant B's queued follow-up intact.
    {:ok, iso} =
      Session.start(core, model: "twostep/#{gate}", cwd: dir, permission_mode: :supervised)

    {:ok, _, _} = Session.subscribe(iso)
    :ok = Session.prompt(iso, "from A", grant: "tok_a")
    assert_receive {:probe, "1", :supervised, _tp_a, nil}
    :ok = Session.follow_up(iso, "from B", grant: "tok_b")
    :ok = Sessions.revoke_grant(core, "tok_a")
    assert_receive {:helyx_event, %Event{type: :turn_end, data: %{outcome: :aborted}}}
    assert final_text(collect_until(:turn_end)) == "aborted,2=supervised"

    # Refused prompts do not reset the idle-stop timer.
    idle_core = start_core([Helyx.Test.Provider], sessions_dir: dir, idle_stop_ms: 80)

    {:ok, idle_s} =
      Session.start(idle_core,
        model: "test/ok",
        cwd: dir,
        sessions_dir: dir,
        permission_mode: :full_access
      )

    ref = Process.monitor(Session.pid(idle_s))

    Enum.each(1..5, fn _ ->
      Process.sleep(25)
      _ = Session.prompt(idle_s, "refused", limits: [permission_mode: :supervised])
    end)

    assert_receive {:DOWN, ^ref, :process, _pid, {:shutdown, :idle}}, 300
  end

  test "mid-turn set_mode delays increases to the next turn while decreases apply immediately" do
    core = start_core([TwoStepProvider, ModeProbeTool], [])

    # Increase (:supervised -> :full_access): tool 2 in turn 1 stays :supervised; turn 2 sees :full_access.
    g1 = :"inc_#{System.unique_integer([:positive])}"
    Process.register(self(), g1)
    {:ok, s1} = Session.start(core, model: "twostep/#{g1}", permission_mode: :supervised)
    {:ok, _, _} = Session.subscribe(s1)
    :ok = Session.prompt(s1, "t1")
    assert_receive {:probe, "1", :supervised, p1, nil}
    :ok = Session.set_mode(s1, permission_mode: :full_access)
    send(p1, :continue)
    assert final_text(collect_until(:turn_end)) == "1=supervised,2=supervised"
    assert turn_text(s1, "t2") == "3=full_access"

    # Decrease (:full_access -> :supervised): rejects supervised steer into full_access provider,
    # and a second increase in the same turn cannot undo the decrease for tool 2.
    Process.unregister(g1)
    g2 = :"dec_#{System.unique_integer([:positive])}"
    Process.register(self(), g2)
    {:ok, s2} = Session.start(core, model: "twostep/#{g2}", permission_mode: :full_access)
    {:ok, _, _} = Session.subscribe(s2)
    :ok = Session.prompt(s2, "t1")
    assert_receive {:probe, "1", :full_access, p2, nil}
    :ok = Session.set_mode(s2, permission_mode: :supervised)

    assert Session.steer(s2, "sup steer", limits: [permission_mode: :supervised]) ==
             {:error, :limits_exceeded}

    :ok = Session.set_mode(s2, permission_mode: :full_access)
    send(p2, :continue)
    assert final_text(collect_until(:turn_end)) == "1=full_access,2=supervised"
  end

  test "providers fail closed on native_tools? when tools are restricted and keep exclusions across refresh" do
    core = start_core([Helyx.Test.Provider, DefaultNativeProvider, Helyx.Test.Tool.Upcase], [])

    assert Session.start(core, model: "native/m", tools: []) ==
             {:error, {:tools_limit_unsupported, "native"}}

    {:ok, restricted} = Session.start(core, model: "test/ok", tools: ["upcase"])

    assert Session.set_model(restricted, "native/m") ==
             {:error, {:tools_limit_unsupported, "native"}}

    {:ok, permitted} = Session.start(core, model: "native/m")
    {:ok, _, _} = Session.subscribe(permitted)
    assert turn_text(permitted, "go") == "native ok"

    # Plugin refresh never restores tools excluded via exclude_tools.
    {:ok, excluded} = Session.start(core, model: "test/tools", exclude_tools: ["upcase"])
    {:ok, _, _} = Session.subscribe(excluded)
    assert turn_text(excluded, "before") == ""
    :ok = Helyx.Core.enable_plugins(core, [ModeProbeTool])
    assert turn_text(excluded, "after") == "mode_probe"

    bad = :"bad_nat_#{System.unique_integer([:positive])}"

    assert Helyx.Core.start_link(name: bad, plugins: [BadNativeProvider]) ==
             {:error, {:invalid_native_tools, BadNativeProvider}}
  end

  test "background runs carry turn grants and limits across revocation and mode broadening", %{
    tmp_dir: dir
  } do
    core = start_core([BgProvider, BgTool], [])
    gate = :"bg_gate_#{System.unique_integer([:positive])}"
    Process.register(self(), gate)

    # 1. Revoking the starting grant kills the background run so no wake turn opens.
    {:ok, s1} =
      Session.start(core, model: "bgprov/#{gate}", cwd: dir, permission_mode: :supervised)

    {:ok, _, _} = Session.subscribe(s1)
    :ok = Session.prompt(s1, "start bg", grant: "tok_bg")
    assert_receive {:bg_live, bg_pid1}
    ref1 = Process.monitor(bg_pid1)
    assert final_text(collect_until(:turn_end)) == "ok"

    :ok = Sessions.revoke_grant(core, "tok_bg")
    assert_receive {:DOWN, ^ref1, :process, ^bg_pid1, _reason}
    refute_receive {:helyx_event, %Event{type: :turn_start}}, 100

    # 2. Broadening from :supervised to :full_access drops the background end instead of waking.
    {:ok, s2} =
      Session.start(core, model: "bgprov/#{gate}", cwd: dir, permission_mode: :supervised)

    {:ok, _, _} = Session.subscribe(s2)
    :ok = Session.prompt(s2, "start bg", grant: "tok_bg2")
    assert_receive {:bg_live, bg_pid2}
    assert final_text(collect_until(:turn_end)) == "ok"

    :ok = Session.set_mode(s2, permission_mode: :full_access)
    send(bg_pid2, :finish)
    assert_receive {:helyx_event, %Event{type: :notice, data: %{text: notice}}}
    assert notice =~ "background result was dropped"
    refute_receive {:helyx_event, %Event{type: :turn_start}}, 150

    # 3. Owner turn with no grant still delivers its background end after broadening mode.
    {:ok, s3} =
      Session.start(core, model: "bgprov/#{gate}", cwd: dir, permission_mode: :supervised)

    {:ok, _, _} = Session.subscribe(s3)
    :ok = Session.prompt(s3, "start bg")
    assert_receive {:bg_live, bg_pid3}
    assert final_text(collect_until(:turn_end)) == "ok"

    :ok = Session.set_mode(s3, permission_mode: :full_access)
    send(bg_pid3, :finish)
    assert final_text(collect_until(:turn_end)) == "ok"
  end
end
