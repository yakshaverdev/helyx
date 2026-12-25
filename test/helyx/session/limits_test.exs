defmodule Helyx.Session.LimitsTest do
  # Focused regressions for persisted tool restrictions, native-tool provider
  # refusal, mid-turn mode narrowing, and per-message `at_most` admission/drain.
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase, only: [start_core: 2, final_text: 1]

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
          {:probe, args["step"], mode, self()}
        )

        receive do: (:continue -> :ok)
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
      if gate == "tools" do
        names = tools |> Enum.map(& &1.name) |> Enum.sort() |> Enum.join(",")
        {:ok, [{:text_delta, "tools=#{names}"}, {:done, %{stop_reason: :end_turn, usage: nil}}]}
      else
        step_stream(gate, messages)
      end
    end

    defp step_stream(gate, messages) do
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
          {:ok,
           [
             {:text_delta, a},
             {:tool_call, %ToolCall{id: "c2", name: "mode_probe", arguments: %{"step" => "2"}}},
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

  defmodule NativeProvider do
    @moduledoc false
    # Omits native_tools?/0: fails closed for tool-restricted sessions.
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

  defmodule FakeTool do
    @moduledoc false
    @behaviour Helyx.Tool
    @impl true
    def name, do: "extra"
    @impl true
    def description, do: "Extra tool"
    @impl true
    def parameters, do: %{"type" => "object"}
    @impl true
    def run(_args, _cwd), do: {:ok, "extra"}
  end

  defmodule GateContext do
    @moduledoc false
    @behaviour Helyx.ModelContext

    @impl true
    def build(context, opts) do
      if length(context.messages) == 1 do
        if pid = Helyx.Core.plugin_config(opts[:core], :prepare_gate) do
          send(pid, {:preparing, self()})
          receive do: (:go -> :ok)
        end
      end

      context
    end
  end

  test "tool restrictions persist across resume, narrow, and fail closed on attach/native", %{
    tmp_dir: dir
  } do
    core =
      start_core([TwoStepProvider, NativeProvider, ModeProbeTool, FakeTool], sessions_dir: dir)

    assert Session.start(core, model: "native/m", tools: ["mode_probe"]) ==
             {:error, {:tools_limit_unsupported, "native"}}

    # Live attach with explicit :tools fails closed on native-tool and unrestricted sessions.
    {:ok, native_live} = Session.start(core, model: "native/m", cwd: dir, sessions_dir: dir)

    assert Session.resume(core, sessions_dir: dir, id: native_live.id, tools: []) ==
             {:error, {:tools_limit_unsupported, "native"}}

    {:ok, open_live} = Session.start(core, model: "twostep/tools", cwd: dir, sessions_dir: dir)

    assert Session.resume(core, sessions_dir: dir, id: open_live.id, tools: ["mode_probe"]) ==
             {:error, :tools_exceeded}

    {:ok, session} =
      Session.start(core,
        model: "twostep/tools",
        cwd: dir,
        sessions_dir: dir,
        tools: ["mode_probe"]
      )

    assert Session.set_model(session, "native/m") ==
             {:error, {:tools_limit_unsupported, "native"}}

    assert {:ok, %{tools: ["mode_probe"]}} = Store.find(Helyx.Core.store(core), session.id)
    :ok = Sessions.stop(session)

    # Resume preserves stored tools (hiding FakeTool "extra") and defaults to :supervised.
    {:ok, resumed, :started} = Session.resume(core, sessions_dir: dir, id: session.id, cwd: dir)
    {:ok, snap, ref} = Session.subscribe(resumed)
    assert snap.permission_mode == :supervised
    :ok = Session.prompt(resumed, "check")
    assert final_text(collect_until(:turn_end)) == "tools=mode_probe"

    assert Session.set_model(resumed, "native/m") ==
             {:error, {:tools_limit_unsupported, "native"}}

    # Live attach with a narrower list refuses; compatible list succeeds.
    assert Session.resume(core, sessions_dir: dir, id: session.id, tools: []) ==
             {:error, :tools_exceeded}

    assert {:ok, ^resumed, :attached} =
             Session.resume(core, sessions_dir: dir, id: session.id, tools: ["mode_probe"])

    Process.demonitor(ref, [:flush])
    :ok = Sessions.stop(resumed)

    # Narrower :tools on stopped resume applies for that process without widening stored tools.
    {:ok, narrowed, :started} =
      Session.resume(core, sessions_dir: dir, id: session.id, cwd: dir, tools: [])

    {:ok, _, _} = Session.subscribe(narrowed)
    :ok = Session.prompt(narrowed, "narrow")
    assert final_text(collect_until(:turn_end)) == "tools="
  end

  test "mid-turn mode increases wait for next turn while decreases stick for the turn", %{
    tmp_dir: dir
  } do
    core = start_core([TwoStepProvider, ModeProbeTool], sessions_dir: dir)

    # Increase: supervised -> full_access mid-turn waits until turn 2.
    gate = :"gate_mode_#{System.unique_integer([:positive])}"
    Process.register(self(), gate)
    {:ok, s1} = Session.start(core, model: "twostep/#{gate}", permission_mode: :supervised)
    {:ok, _, _} = Session.subscribe(s1)
    :ok = Session.prompt(s1, "turn 1")
    assert_receive {:probe, "1", :supervised, tool1}
    :ok = Session.set_mode(s1, permission_mode: :full_access)
    send(tool1, :continue)
    assert final_text(collect_until(:turn_end)) =~ "1=supervised,2=supervised"
    :ok = Session.prompt(s1, "turn 2")
    assert final_text(collect_until(:turn_end)) =~ "3=full_access"

    # Decrease: full_access -> supervised applies to step 2 and is not undone by a later increase.
    {:ok, s2} = Session.start(core, model: "twostep/#{gate}", permission_mode: :full_access)
    {:ok, _, _} = Session.subscribe(s2)
    :ok = Session.prompt(s2, "turn 1")
    assert_receive {:probe, "1", :full_access, tool2}
    :ok = Session.set_mode(s2, permission_mode: :supervised)

    assert Session.steer(s2, "sup steer", at_most: %{permission_mode: :supervised}) ==
             {:error, :mode_exceeded}

    :ok = Session.set_mode(s2, permission_mode: :full_access)
    send(tool2, :continue)
    assert final_text(collect_until(:turn_end)) =~ "1=full_access,2=supervised"
  end

  test "at_most rejects broader modes and drops queued steers and follow-ups when modes widen", %{
    tmp_dir: dir
  } do
    core =
      start_core([TwoStepProvider, ModeProbeTool, GateContext],
        sessions_dir: dir,
        plugin_config: %{prepare_gate: self()}
      )

    gate = :"gate_at_most_#{System.unique_integer([:positive])}"
    Process.register(self(), gate)

    {:ok, full} = Session.start(core, model: "twostep/#{gate}", permission_mode: :full_access)

    assert Session.prompt(full, "hi", at_most: %{permission_mode: :supervised}) ==
             {:error, :mode_exceeded}

    assert Session.prompt(full, "hi", at_most: %{interaction_mode: :plan}) ==
             {:error, :mode_exceeded}

    assert Session.prompt(full, "hi", at_most: %{permission_mode: :bogus}) ==
             {:error, :invalid_mode}

    {:ok, sup} =
      Session.start(core,
        model: "twostep/#{gate}",
        permission_mode: :supervised,
        interaction_mode: :plan
      )

    {:ok, _, _} = Session.subscribe(sup)
    :ok = Session.prompt(sup, "start")
    assert_receive {:preparing, prep1}

    # Queue a steer while preparing and a follow-up; then widen both modes before submit/drain.
    :ok = Session.steer(sup, "guarded steer", at_most: %{permission_mode: :supervised})
    :ok = Session.follow_up(sup, "guarded follow", at_most: %{interaction_mode: :plan})
    :ok = Session.set_mode(sup, permission_mode: :full_access, interaction_mode: :default)
    send(prep1, :go)

    assert_receive {:helyx_event, %Event{type: :queue_dropped, data: %{messages: [dropped_s]}}}
    assert Message.text(dropped_s) == "guarded steer"

    assert_receive {:probe, "1", :supervised, tool}
    send(tool, :continue)
    _turn1 = collect_until(:turn_end)

    assert_receive {:helyx_event, %Event{type: :queue_dropped, data: %{messages: [dropped_f]}}}
    assert Message.text(dropped_f) == "guarded follow"
    refute_receive {:helyx_event, %Event{type: :turn_start}}, 100
  end
end
