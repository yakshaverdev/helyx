defmodule Helyx.Session.SummaryTest do
  # The Helyx summary of a model provider (docs/features/summary-compaction.md),
  # through the session with `Helyx.Test.SummaryProvider` and `Helyx.Test.SummaryPlugin`.
  use ExUnit.Case, async: true

  import Helyx.Test.Events

  alias Helyx.{Context, Core, Message, Session, Summary}
  alias Helyx.Message.ToolCall
  alias Helyx.Session.Server.Flow
  alias Helyx.Test.{Connected, SessionCase, SessionFile, SummaryPlugin, SummaryProvider}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    core = :"core_#{System.unique_integer([:positive])}"
    plugins = [SummaryProvider, SummaryPlugin, Connected]
    start_supervised!({Core, name: core, plugins: plugins, sessions_dir: dir})
    %{core: core}
  end

  # #750: summary call gets provider_opts; output-limit.md decision 9: no max_output_tokens.
  test "auto summary persists, forwards opts, and resumes", %{core: core, tmp_dir: dir} do
    p_opts = [report: self()]
    opts = [model: "sum/m", sessions_dir: dir, max_output_tokens: 5, provider_opts: p_opts]
    {:ok, session} = Session.start(core, opts)
    {:ok, _, ref} = Session.subscribe(session)
    turn(session, "hello")
    assert_receive {:sum_init, turn_init}
    assert turn_init[:report] == self() and turn_init[:max_output_tokens] == 5

    events = turn(session, "summarize:ok")
    assert_receive {:sum_init, sum_init}
    assert sum_init[:report] == self() and sum_init[:max_output_tokens] == nil
    assert [%{trigger: :auto, tokens_before: 42, tokens_after: nil}] = compactions(events)

    # Summary call adds no message; model gets the summary and kept message only.
    assert [%{role: :user} = user, %{role: :assistant} = answer] = messages(events)
    assert Message.text(answer) == "user:S:the summary\nuser:summarize:ok"
    assert outcome(events) == %{outcome: :done}

    # The prompt is the last message before the summary too (#712).
    kept = user.id
    [entry] = for %{"type" => "summary"} = e <- SessionFile.entries(core, session.id), do: e
    assert %{"summary" => "the summary", "first_kept_id" => ^kept, "last_id" => ^kept} = entry
    assert entry["tokens_before"] == 42

    # Full history stays in transcript; `Helyx.Tool.transcript/0` gets from the kept message.
    await_call_end(session)
    assert length(state(session).transcript) == 4
    assert [%{id: ^kept}, _] = GenServer.call(Session.pid(session), :transcript)
    Process.demonitor(ref, [:flush])
    SessionCase.stop_session(session, &GenServer.stop/1)

    {:ok, resumed, _} = Session.resume(core, sessions_dir: dir, id: session.id)
    {:ok, _, _} = Session.subscribe(resumed)
    assert %Summary{text: "the summary", first_kept_id: ^kept} = state(resumed).summary
    assert state(resumed).compacted == {kept, nil}
    assert final(turn(resumed, "next")) =~ "user:S:the summary\nuser:summarize:ok\nassistant:"
  end

  # docs/features/summary-compaction.md, decision 4: turn goes on with last summary.
  test "failed or oversized summaries keep previous summary and turn continues", %{core: core} do
    session = start(core)
    turn(session, "summarize:ok")
    await_call_end(session)
    summary = state(session).summary

    for {mode, error} <- [
          {"fail", ":boom"},
          {"empty", "the summary is empty"},
          {"cut", "the summary ended with the stop reason max_tokens"},
          {"tool", "{:bad_summary_event"}
        ] do
      events = turn(session, "summarize:" <> mode)
      assert compactions(events) == [], "mode=#{mode}"
      assert [%{text: text}] = of_type(events, :notice)
      prefix = "the summary failed: " <> error
      assert String.starts_with?(text, prefix), "mode=#{mode}: got #{inspect(text)}"
      assert outcome(events) == %{outcome: :done}
      pat = ~r/^user:S:the summary\nuser:summarize:ok\n.*user:summarize:#{mode}$/s
      assert final(events) =~ pat
      assert state(session).summary == summary
      await_call_end(session)
    end

    # 65,536 bytes is kept; one byte more fails and keeps the previous summary.
    assert [_] = compactions(turn(session, "summarize:max"))
    assert byte_size(state(session).summary.text) == 65_536
    await_call_end(session)
    events = turn(session, "summarize:big")
    assert compactions(events) == []
    over = "the summary failed: the summary is over 65536 bytes"
    assert [%{text: ^over}] = of_type(events, :notice)
    assert byte_size(state(session).summary.text) == 65_536
  end

  test "bad plans, manual /compact, and connected provider trigger", %{core: core} do
    session = start(core)

    turn(session, "hello")
    assert :ok = Session.compact(session, "fail")
    events = collect_until(:turn_end)
    assert %{outcome: :error, error: "the summary failed: :boom"} = outcome(events)
    assert state(session).summary == nil
    await_call_end(session)

    turn(session, "plugin_error")
    assert :ok = Session.compact(session)
    assert outcome(collect_until(:turn_end)) == %{outcome: :error, error: "nope"}

    turn(session, "hello")
    assert :ok = Session.compact(session, "keep the plan")
    events = collect_until(:turn_end)
    assert [%{trigger: :manual, tokens_before: 42}] = compactions(events)
    assert messages(events) == []
    assert outcome(events) == %{outcome: :done}
    assert state(session).summary.text == "the summary"

    for text <- ["summarize:again", "summarize:bad_id"] do
      events = turn(session, text)
      assert %{outcome: :error, error: error} = outcome(events)
      assert error =~ "bad_context", "text=#{text}: got #{inspect(error)}"
      await_call_end(session)
    end

    Process.register(self(), Connected.controller(core))
    {:ok, conn} = Session.start(core, model: "conn/echo")
    {:ok, _, _} = Session.subscribe(conn)
    :ok = Session.prompt(conn, "summarize:ok")
    assert_receive {:compact, nil}
  end

  # A suspended hands process stands in for a release that blocks it (#677).
  test "summary call abort, busy hands wait, and unconfirmed hands refusal", %{core: core} do
    session = start(core)
    :ok = Session.prompt(session, "summarize:hang")
    # The pid is nil until the hands answer the start (#724).
    await_summary(session, &match?(%{status: :running, pid: p} when is_pid(p), &1))
    pid = state(session).summary_call.pid
    ref = Process.monitor(pid)
    assert :ok = Session.abort(session)
    assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :aborted}}
    assert %{phase: %Flow.Idle{}, summary_call: nil, summary: nil} = state(session)
    assert outcome(collect_until(:turn_end)) == %{outcome: :aborted}

    # Abort before summary start is answered stops its process at the answer.
    hands = park_summary(session, "summarize:hang")
    abort = Task.async(fn -> Session.abort(session) end)
    assert outcome(collect_until(:turn_end)) == %{outcome: :aborted}
    assert Task.yield(abort, 0) == nil
    :sys.resume(hands)
    assert :ok = Task.await(abort)
    assert %{phase: %Flow.Idle{}, summary_call: nil} = state(session)

    # Summary start waits for busy hands while session stays responsive.
    turn(session, "hello")
    hands = park_summary(session, "summarize:ok")
    assert {:error, :turn_running} = Session.prompt(session, "again")
    :sys.resume(hands)
    events = collect_until(:turn_end)
    assert [%{trigger: :auto}] = compactions(events)
    assert outcome(events) == %{outcome: :done}
    await_call_end(session)

    # A refused summary start is a failed summary, and the turn goes on.
    :sys.replace_state(hands, &%{&1 | unconfirmed: [:test]})
    events = turn(session, "summarize:ok")
    assert [%{text: text}] = of_type(events, :notice)
    assert String.starts_with?(text, "the summary failed: a resource from an earlier call")
    assert compactions(events) == []
    assert outcome(events) == %{outcome: :done}
  end

  defmodule PlanPlugin do
    @moduledoc false
    @behaviour Helyx.Compaction
    @impl true
    def compact(_context, opts), do: opts[:result]
  end

  test "the plan check of the context build, at its bounds" do
    user = %{Message.user("hi") | id: "u1"}
    call = %ToolCall{id: "c", name: "bash", arguments: %{}}
    context = %Context{messages: [user, %{Message.tool_result(call, {:ok, "r"}) | id: "t1"}]}
    plan = %Summary.Plan{context: %Context{}, first_kept_id: "u1", tokens_before: 0}
    prepare = &Helyx.Session.Stream.prepare(nil, PlanPlugin, context, [result: &1] ++ &2)
    bad = {:error, {:bad_context, :compaction}}

    for tokens <- [0, 1_000_000_000], p = %{plan | tokens_before: tokens} do
      actual = prepare.({:summarize, p}, trigger: :auto)
      assert actual == {:summarize, p}, "tokens=#{tokens}: got #{inspect(actual)}"
    end

    for {k, vals} <- [
          tokens_before: [-1, 1_000_000_001, nil, 1.0],
          first_kept_id: ["t1", "u2"],
          context: [%{}, %Context{messages: [user | :tail]}, %Context{tools: [:t | :tail]}],
          extra: [1]
        ],
        v <- vals do
      actual = prepare.({:summarize, Map.put(plan, k, v)}, trigger: :auto)
      assert actual == bad, "#{k}=#{inspect(v)}: got #{inspect(actual)}"
    end

    assert prepare.({:summarize, plan}, trigger: nil) == bad
    assert prepare.({:error, "nope"}, trigger: :auto) == {:error, "nope"}
    assert prepare.({:error, :nope}, trigger: :auto) == bad
  end

  defp start(core) do
    {:ok, session} = Session.start(core, model: "sum/m")
    {:ok, _, _} = Session.subscribe(session)
    session
  end

  defp park_summary(session, text) do
    hands = state(session).hands
    :sys.suspend(hands)
    :ok = Session.prompt(session, text)
    await_summary(session, &match?(%{pid: nil, start: r} when is_reference(r), &1))
    hands
  end

  defp turn(session, text) do
    :ok = Session.prompt(session, text)
    collect_until(:turn_end)
  end

  defp state(session), do: :sys.get_state(Session.pid(session))
  defp outcome(events), do: List.last(events).data
  defp compactions(events), do: of_type(events, :compaction)
  defp await_summary(session, pred), do: wait_until(fn -> pred.(state(session).summary_call) end)
  # Summary call's process ends after `done`; next call comes after `provider_down`.
  defp await_call_end(session), do: await_summary(session, &is_nil/1)
  defp final(events), do: events |> messages() |> List.last() |> Message.text()
end
