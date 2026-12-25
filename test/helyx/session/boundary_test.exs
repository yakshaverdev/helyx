defmodule Helyx.Session.BoundaryTest do
  # Tool specs, tool checks, and the cwd at the session boundary, model
  # switches by set_model/2, and the start errors that a client sees.
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase

  alias ExUnit.CaptureLog
  alias Helyx.{Core, Event, Session, Sessions, Store}
  alias Helyx.Test.{Provider, SessionFile}
  alias Helyx.Test.Tool, as: TestTool

  setup :start_core

  defp start_subscribed(core, opts) do
    {:ok, session} = Session.start(core, opts)
    {:ok, _, ref} = Session.subscribe(session)
    {session, ref}
  end

  defp close_session(session, ref) do
    Process.demonitor(ref, [:flush])
    stop_session(session, &GenServer.stop/1)
  end

  defp prompt_turn(session, text) do
    :ok = Session.prompt(session, text)
    collect_until(:turn_end)
  end

  defp isolated_core(dir, module) do
    d = Path.join(dir, "case_#{System.unique_integer([:positive])}")
    {start_core([Provider, TestTool.Upcase, module], sessions_dir: d), d}
  end

  defp assert_clean_core(core) do
    assert DynamicSupervisor.count_children(Core.session_supervisor(core)).active == 0
    assert Helyx.DB.all(Core.store(core), "SELECT id FROM sessions") == {:ok, []}
  end

  defp assert_eq(actual, expected, label) do
    assert actual == expected, "#{label}: got #{inspect(actual)}, want #{inspect(expected)}"
  end

  describe "tool specs at the session boundary (#142)" do
    # One bad test tool per rule of `Helyx.Tool.specs/1`, with the label the
    # error gives. Each row holds the quoted callback bodies.
    @empty Macro.escape(%{})
    @big_params Macro.escape(%{"type" => "object", "x" => String.duplicate("p", 16_384)})
    @bad_specs [
      {Helyx.SessionTest.EmptyName, "", "d", @empty, "Helyx.SessionTest.EmptyName"},
      {Helyx.SessionTest.AtomName, :bad, "d", @empty, "Helyx.SessionTest.AtomName"},
      {Helyx.SessionTest.BytesName, <<"b", 255>>, "d", @empty, "Helyx.SessionTest.BytesName"},
      {Helyx.SessionTest.NilDesc, "t", nil, @empty, "t"},
      {Helyx.SessionTest.BytesDesc, "t", <<"d", 255>>, @empty, "t"},
      {Helyx.SessionTest.LongDesc, "t", String.duplicate("d", 4_097), @empty, "t"},
      {Helyx.SessionTest.ListParams, "t", "d", [], "t"},
      {Helyx.SessionTest.AtomKeys, "t", "d", Macro.escape(%{type: "object"}), "t"},
      {Helyx.SessionTest.TupleParams, "t", "d", Macro.escape(%{"type" => {:object}}), "t"},
      {Helyx.SessionTest.BytesParams, "t", "d", Macro.escape(%{"type" => <<255>>}), "t"},
      {Helyx.SessionTest.BigParams, "t", "d", @big_params, "t"}
    ]

    for {module, name, description, parameters, _label} <- @bad_specs do
      defmodule module do
        @moduledoc false
        @behaviour Helyx.Tool

        @impl true
        def name, do: unquote(name)
        @impl true
        def description, do: unquote(description)
        @impl true
        def parameters, do: unquote(parameters)
        @impl true
        def run(_args, _cwd), do: {:ok, ""}
      end
    end

    defmodule Counted do
      @moduledoc false
      # Each spec callback tells the test process that it ran.
      @behaviour Helyx.Tool

      defp ran(cb), do: send(:persistent_term.get({__MODULE__, :observer}), {:spec_callback, cb})

      @impl true
      def name, do: tap("counted", fn _ -> ran(:name) end)
      @impl true
      def description, do: tap("Counts.", fn _ -> ran(:description) end)
      @impl true
      def parameters, do: tap(%{"type" => "object"}, fn _ -> ran(:parameters) end)
      @impl true
      def run(_args, _cwd), do: {:ok, ""}
    end

    @tag :tmp_dir
    test "start and resume reject each bad spec and make nothing", %{tmp_dir: dir} do
      for {module, _name, _description, _parameters, label} <- @bad_specs do
        {core, d} = isolated_core(dir, module)
        expected = {:error, {:bad_tool_spec, label}}
        opts = [sessions_dir: d]
        assert_eq(Session.start(core, [model: "test/ok"] ++ opts), expected, "start #{module}")
        assert_eq(Session.resume(core, opts), expected, "resume #{module}")
        assert_clean_core(core)
      end
    end

    test "the spec callbacks run once per session, not per provider call" do
      :persistent_term.put({Counted, :observer}, self())
      on_exit(fn -> :persistent_term.erase({Counted, :observer}) end)
      {session, _ref} = start_subscribed(start_core([Provider, Counted]), model: "test/ok")

      for t <- ["one", "two"], do: assert(stop_reason(prompt_turn(session, t)) == :end_turn)
      for cb <- [:name, :description, :parameters], do: assert_received({:spec_callback, ^cb})
      refute_received {:spec_callback, _}
    end
  end

  describe "tool checks and concurrent?/0 at the session boundary (#150, #734)" do
    # Tools exercising invalid `check/0` (#150) and `concurrent?/0` (#734) callbacks.
    @fce FunctionClauseError
    @check_tools [
      {Helyx.SessionTest.CheckBadValue, "checked", :check, :yes, @fce},
      {Helyx.SessionTest.CheckAtomReason, "checked", :check, {:error, :enoent}, @fce},
      {Helyx.SessionTest.CheckBytesReason, "checked", :check, {:error, <<"x", 255>>}, MatchError},
      {Helyx.SessionTest.ConcurrentBadValue, "maybe", :concurrent?, :yes, MatchError},
      {Helyx.SessionTest.NotConcurrent, "alone", :concurrent?, false, nil}
    ]

    for {module, name, callback, body, _expected} <- @check_tools do
      defmodule module do
        @moduledoc false
        @behaviour Helyx.Tool

        @impl true
        def name, do: unquote(name)
        @impl true
        def description, do: "d"
        @impl true
        def parameters, do: %{}
        @impl true
        def run(_args, _cwd), do: {:ok, ""}
        @impl true
        def unquote(callback)(), do: unquote(body)
      end
    end

    # A failed check is an error; a value outside the contract raises.
    defp checked(exc, start, _label) when is_atom(exc), do: assert_raise(exc, start)
    defp checked(error, start, label), do: assert_eq(start.(), error, label)

    # With no `:cwd`, the folder comes from the header of the id (#758); a
    # lookup would give `:not_found`, and `"nope/x"` would give `:unknown_provider`.
    defp assert_check_rejected(core, d, mod, expected) do
      calls = [
        {"start", fn -> Session.start(core, model: "test/ok", sessions_dir: d) end},
        {"bad model", fn -> Session.start(core, model: "nope/x", sessions_dir: d) end},
        {"resume", fn -> Session.resume(core, sessions_dir: d) end},
        {"sessions id", fn -> Sessions.resume(core, id: Session.Id.new()) end},
        {"session id", fn -> Session.resume(core, sessions_dir: d, id: Session.Id.new()) end}
      ]

      for {label, call} <- calls, do: checked(expected, call, "#{inspect(mod)} #{label}")
      assert_clean_core(core)
    end

    @tag :tmp_dir
    test "start and resume reject failed checks before model or lookup", %{tmp_dir: dir} do
      unavail = {:error, {:tool_unavailable, "unavailable", "the frob is missing"}}

      for {module, expected} <- [
            {TestTool.Unavailable, unavail}
            | for({m, _, _, _, e} <- @check_tools, e, do: {m, e})
          ] do
        {core, d} = isolated_core(dir, module)
        assert_check_rejected(core, d, module, expected)
      end
    end

    test "a tool without concurrent?/0 is not concurrent; one with it gives its value" do
      # The Core registration loads each module, so `function_exported?/3` sees it.
      tools = [TestTool.Upcase, TestTool.Together, Helyx.SessionTest.NotConcurrent]
      {:ok, specs} = Helyx.Tool.specs(start_core([Provider | tools]))
      assert Helyx.Tool.concurrent(specs) == MapSet.new(["together"])
    end
  end

  describe "cwd and provider options at the session boundary (#140, #750)" do
    @tag :tmp_dir
    test "start and resume reject invalid cwd and provider_opts", %{core: core, tmp_dir: dir} do
      for {key, values, reason} <- [
            {:cwd, [:repo, ~c"/repo", <<"/repo", 255>>, "/re\0po"], :invalid_cwd},
            {:provider_opts, [%{persist: false}, [{"persist", false}], [:persist], :none],
             :invalid_provider_opts}
          ],
          value <- values do
        label = "#{key}=#{inspect(value)}"
        opts = [{key, value}, {:sessions_dir, dir}]
        assert_eq(Session.start(core, [model: "test/ok"] ++ opts), {:error, reason}, label)
        assert_eq(Session.resume(core, opts), {:error, reason}, "resume #{label}")
      end

      assert_clean_core(core)
    end
  end

  describe "user text at the session boundary (#672)" do
    # The size check comes first, so non-UTF-8 over the bound gets :text_too_large;
    # at the bound the UTF-8 check runs.
    defp refused_everywhere(session, at) do
      bad = <<255>> <> binary_part(at, 1, byte_size(at) - 1)
      big = :text_too_large
      cases = [{at <> "a", big}, {<<255>> <> at, big}, {bad, :invalid_utf8}]

      for {text, reason} <- cases, op <- [:prompt, :steer, :follow_up, :compact] do
        assert_eq(apply(Session, op, [session, text]), {:error, reason}, "#{op} #{reason}")
      end
    end

    test "oversized or invalid UTF-8 text is refused; at-bound succeeds", %{core: core} do
      assert Session.max_text_bytes() == 4_194_304
      # 4-byte characters up to the bound exactly.
      at = String.duplicate("😀", div(Session.max_text_bytes(), 4))
      {idle, i_ref} = start_subscribed(core, model: "test/ok")
      refused_everywhere(idle, at)
      refute_received {:helyx_event, _}

      for op <- [:prompt, :steer, :follow_up] do
        :ok = apply(Session, op, [idle, at])
        assert user_texts(collect_until(:turn_end)) == [at]
      end

      :ok = Session.compact(idle, at)
      assert %{origin: :compaction} = hd(collect_until(:turn_end)).data
      close_session(idle, i_ref)

      # Refused text during a running turn leaves no queue entry.
      {running, _r_ref} = start_subscribed(core, model: gated_model())
      :ok = Session.prompt(running, "hello")
      assert_receive {:waiting, stream}
      refused_everywhere(running, at)
      :ok = Session.follow_up(running, at)
      send(stream, :go)
      first = collect_until(:turn_end)
      assert user_texts(first) == ["hello"]
      assert queue_counts(first) == [%{steers: 0, follow_ups: 1, running: 0, held: 0, waiting: 0}]
      assert_receive {:waiting, stream}
      send(stream, :go)
      assert user_texts(collect_until(:turn_end)) == [at]
    end
  end

  describe "set_model/2" do
    defp switch_model(session, model) do
      assert :ok = Session.set_model(session, model)
      assert_receive {:helyx_event, %Event{type: :model_change} = event}
      event
    end

    defp entries(core, session), do: SessionFile.entries(core, session.id)

    @tag :tmp_dir
    test "switches, rejects bad refs, persists, and resumes", %{core: core, tmp_dir: dir} do
      long = "test/" <> String.duplicate("m", 252)
      assert Session.start(core, model: long) == {:error, {:invalid_model_ref, long}}
      assert Session.start(core, model: "test/a b") == {:error, {:invalid_model_ref, "test/a b"}}

      {session, ref} = start_subscribed(core, model: "test/ok", sessions_dir: dir)
      last = fn -> List.last(entries(core, session)) end
      first = prompt_turn(session, "one")
      assert final_text(first) == "ok"

      # A rejected ref leaves the model, the store, and the event stream unchanged.
      before = entries(core, session)
      assert Session.set_model(session, "nope/model") == {:error, {:unknown_provider, "nope"}}
      assert Session.set_model(session, "test") == {:error, {:invalid_model_ref, "test"}}
      assert {:error, {:invalid_model_ref, _}} = Session.set_model(session, <<"test/", 255>>)
      assert {snapshot(session).model, entries(core, session)} == {"test/ok", before}
      refute_received {:helyx_event, _}

      change = switch_model(session, "other/any")
      assert {change.data, change.turn_id} == {%{model: "other/any"}, nil}
      assert change.seq == List.last(first).seq + 1
      refute_received {:helyx_event, _}
      assert snapshot(session).model == "other/any"
      after_switch = entries(core, session)
      assert length(after_switch) == length(before) + 1
      assert %{"type" => "model_change", "model" => "other/any"} = List.last(after_switch)

      second = prompt_turn(session, "two")
      assert {final_text(second), final_message(second).model} == {"from other", "other/any"}
      assert hd(second).seq == change.seq + 1

      # Switching back works, and switching to the current model is recorded like any other.
      switch_model(session, "test/ok")
      assert final_text(prompt_turn(session, "three")) == "ok"
      before_same = length(entries(core, session))
      assert switch_model(session, "test/ok").data == %{model: "test/ok"}
      refute_received {:helyx_event, _}
      after_same = entries(core, session)
      assert length(after_same) == before_same + 1
      assert %{"type" => "model_change", "model" => "test/ok"} = List.last(after_same)

      # 256 bytes, every model byte doubled by the JSON encoding, stays under 660 bytes.
      quoted = "test/" <> String.duplicate("\"", 251)
      switch_model(session, quoted)
      max_entry = last.()
      assert %{"type" => "model_change", "model" => ^quoted} = max_entry
      assert byte_size(JSON.encode!(max_entry)) <= 660

      # A persisted switch survives resume.
      switch_model(session, "other/any")
      close_session(session, ref)
      {:ok, resumed, _} = Session.resume(core, sessions_dir: dir, id: session.id)
      assert {:ok, %{model: "other/any"}, _} = Session.subscribe(resumed)
      assert final_text(prompt_turn(resumed, "hello")) == "from other"
    end

    test "a switch during a turn takes effect on the next turn", %{core: core} do
      {session, _ref} = start_subscribed(core, model: "test/steer")
      :ok = Session.prompt(session, "hello")

      assert_receive {:helyx_event,
                      %Event{type: :message_end, data: %{message: %{role: :assistant}}}}

      :ok = Session.set_model(session, "other/any")
      :ok = Session.follow_up(session, "again")
      assert_receive {:helyx_event, %Event{type: :model_change, turn_id: nil}}

      # The running turn makes its second provider call on the old model.
      running = collect_until(:turn_end)
      assert {final_text(running), final_message(running).model} == {"hello", "test/steer"}
      assert final_text(collect_until(:turn_end)) == "from other"
    end

    @tag :tmp_dir
    test "a switch still works when the store cannot be written", %{core: core, tmp_dir: dir} do
      {session, _ref} = start_subscribed(core, model: "test/ok", sessions_dir: dir)
      store = Core.store(core)
      before = entries(core, session)
      :ok = Store.execute(store, "PRAGMA query_only = ON")
      log = CaptureLog.capture_log(fn -> assert :ok = Session.set_model(session, "other/any") end)
      assert log =~ "persistence off"
      assert_receive {:helyx_event, %Event{type: :notice, turn_id: nil}}
      assert_receive {:helyx_event, %Event{type: :model_change, turn_id: nil}}
      assert snapshot(session).model == "other/any"

      # Persistence stays off: with writes restored, a turn writes nothing.
      :ok = Store.execute(store, "PRAGMA query_only = OFF")
      assert final_text(prompt_turn(session, "hello")) == "from other"
      assert entries(core, session) == before
    end
  end
end
