defmodule Helyx.Session.AskTest do
  # A tool call asks the clients and waits for the first answer
  # (`Helyx.Tool.ask/1`, `Helyx.Session.answer/3`,
  # docs/features/question-tool.md).
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2, snapshot: 1, wait_until: 1]
  import Helyx.Test.SessionCase, only: [final_text: 1, start_core: 1]

  alias Helyx.Event
  alias Helyx.Message
  alias Helyx.Session
  alias Helyx.Session.Input

  setup do
    %{core: start_core([Helyx.Test.Provider, Helyx.Test.Tool.Ask])}
  end

  defp start(core, model) do
    {:ok, session} = Session.start(core, model: "test/#{model}")
    {:ok, _snapshot, _ref} = Session.subscribe(session, answers: true)
    :ok = Session.prompt(session, "go")
    session
  end

  defp spawn_client(session, body) do
    test = self()

    pid =
      spawn_link(fn ->
        {:ok, _, _} = Session.subscribe(session, answers: true)
        send(test, :subscribed)
        body.()
      end)

    assert_receive :subscribed
    pid
  end

  defp next_ask, do: hd(of_type(collect_until(:ask), :ask))
  defp next_ask_end, do: hd(of_type(collect_until(:ask_end), :ask_end))

  defp results(events) do
    for %{message: m} <- of_type(events, :tool_execution_end), do: {m.is_error, Message.text(m)}
  end

  # A JSON object whose JSON has `bytes` bytes: `{"t":"` and `"}` around the text.
  defp answer_of(bytes), do: %{"t" => String.duplicate("a", bytes - 8)}

  test "answer delivery, validation, actor, abort, and idle/missing errors", %{core: core} do
    session = start(core, "ask")
    assert %Event{data: ask, turn_id: turn_id} = List.last(collect_until(:ask))
    assert %{ask_id: id, call_id: "a1", tool: "ask", request: %{"q" => "one"}} = ask
    assert Helyx.Session.Id.valid?(id) and turn_id != nil
    assert snapshot(session).asks == [ask]
    assert Session.answer(session, "a1", %{"pick" => ["y"]}) == {:error, :not_waiting}
    assert Session.answer(session, id, %{"pick" => ["x"], "n" => 1.5}) == :ok
    assert Session.answer(session, id, %{"pick" => ["y"]}) == {:error, :not_waiting}

    events = collect_until(:turn_end)
    assert of_type(events, :ask_end) == [%{ask_id: id, outcome: :answered}]
    assert results(events) == [{false, ~s({"n":1.5,"pick":["x"]})}]
    assert final_text(events) == ~s({"n":1.5,"pick":["x"]})
    assert snapshot(session).asks == []

    # An ask with no running call gets :not_running; a missing session gets :session_not_found.
    pid = Session.pid(session)
    assert GenServer.call(pid, {:ask, :tool, "a1", "ask", %{}}) == {:error, :not_running}
    missing = %Session{id: "nosuchsessi0", core: core}
    assert Session.answer(missing, "a1", %{}) == {:error, :session_not_found}

    # Session 2: invalid answers/actors are rejected; a max-size 16 KiB answer with actor succeeds.
    s2 = start(core, "ask")
    %{ask_id: id2} = next_ask()

    bad_values =
      ["text", [1], %{q: "atom key"}, %{"q" => <<255>>}, %{<<255>> => 1}, %{"q" => :atom}] ++
        [%{"q" => {1, 2}}, %{"q" => [1 | 2]}, %{"q" => 10 ** 100}, %{"q" => self()}] ++
        [URI.parse("http://x"), answer_of(16_385), %{"q" => String.duplicate("é", 8_189)}]

    for bad <- bad_values do
      actual = Session.answer(s2, id2, bad)
      assert actual == {:error, :invalid_answer}, "#{inspect(bad)}: got #{inspect(actual)}"
    end

    assert byte_size(JSON.encode!(answer_of(16_384))) == 16_384
    assert Session.check_answer(answer_of(16_385)) == {:error, :invalid_answer}
    assert Session.check_answer(answer_of(16_384)) == :ok
    actor = %{id: "u1", name: "Ada"}
    assert Session.answer(s2, id2, %{}, actor: %{id: ""}) == {:error, :invalid_actor}
    assert Session.answer(s2, id2, answer_of(16_384), actor: actor) == :ok
    events2 = collect_until(:turn_end)
    assert of_type(events2, :ask_end) == [%{ask_id: id2, outcome: :answered, actor: actor}]
    assert [{false, text}] = results(events2)
    assert byte_size(text) == 16_384

    # Session 3: abort ends the ask before turn_end, and the call is aborted.
    s3 = start(core, "ask")
    %{ask_id: id3} = next_ask()
    :ok = Session.abort(s3)
    events3 = collect_until(:turn_end)
    assert of_type(events3, :ask_end) == [%{ask_id: id3, outcome: :ended}]
    types = Enum.map(events3, & &1.type)
    ask_end_idx = Enum.find_index(types, &(&1 == :ask_end))
    turn_end_idx = Enum.find_index(types, &(&1 == :turn_end))
    assert is_integer(ask_end_idx) and is_integer(turn_end_idx) and ask_end_idx < turn_end_idx
    assert results(events3) == [{true, "aborted"}]
    assert Session.answer(s3, id3, %{}) == {:error, :not_waiting}
    assert snapshot(s3).asks == []
  end

  test "with no answering subscriber, or after the last one disconnects, ask returns no_client",
       %{core: core} do
    {:ok, session} = Session.start(core, model: "test/ask")
    client = spawn_client(session, fn -> receive do: (:stop -> :ok) end)
    send(client, :stop)
    wait_until(fn -> :sys.get_state(Session.pid(session)).subscribers == %{} end)
    {:ok, _snapshot, _ref} = Session.subscribe(session)
    :ok = Session.prompt(session, "go")
    events = collect_until(:turn_end)
    assert of_type(events, :ask) == []
    assert results(events) == [{true, "no_client"}]
  end

  test "two calls ask at once; each answer ends its own ask", %{core: core} do
    session = start(core, "ask2")
    asks = [next_ask(), next_ask()]

    assert [
             %{call_id: "a1", tool: "ask", request: %{"q" => "one"}},
             %{call_id: "a2", tool: "ask", request: %{"q" => "two"}}
           ] = Enum.sort_by(asks, & &1.call_id)

    assert snapshot(session).asks == asks
    %{"a1" => one, "a2" => two} = Map.new(asks, &{&1.call_id, &1.ask_id})
    assert one != two
    assert Session.answer(session, two, %{"to" => "two"}) == :ok
    assert next_ask_end() == %{ask_id: two, outcome: :answered}
    assert snapshot(session).asks == Enum.reject(asks, &(&1.ask_id == two))
    assert Session.answer(session, one, %{"to" => "one"}) == :ok
    events = collect_until(:turn_end)
    assert Enum.sort(results(events)) == [{false, ~s({"to":"one"})}, {false, ~s({"to":"two"})}]
  end

  # Two clients answer; the late answer to the first ask of a call must not
  # reach its second ask (merge gate of #744).
  test "a late answer to an ended ask is refused; the next ask of the call stays open",
       %{core: core} do
    session = start(core, "ask_twice")
    test = self()

    late =
      spawn_client(session, fn ->
        receive do
          {:answer, key} -> send(test, {:late, Session.answer(session, key, %{"n" => 2})})
        end
      end)

    first = next_ask()
    assert Session.answer(session, first.ask_id, %{"n" => 1}) == :ok
    second = next_ask()
    assert second.request == %{"q" => "two"}
    send(late, {:answer, first.ask_id})
    assert_receive {:late, {:error, :not_waiting}}
    assert snapshot(session).asks == [second]
    assert Session.answer(session, second.ask_id, %{"n" => 3}) == :ok
    assert results(collect_until(:turn_end)) == [{false, ~s({"n":1}\n{"n":3})}]
  end

  @tag :capture_log
  test "a call that ends while it asks ends its ask; the other ask stays", %{core: core} do
    session = start(core, "ask2")
    _ = [next_ask(), next_ask()]
    # The caller of the ask is the Task of the call.
    %{phase: %{turn: %{asks: asks}}} = :sys.get_state(Session.pid(session))
    [{one, {task, _tag}, _ask, _monitor}] = for {_, _, %{call_id: "a1"}, _} = e <- asks, do: e
    Process.exit(task, :kill)
    assert next_ask_end() == %{ask_id: one, outcome: :ended}
    assert [%{call_id: "a2", ask_id: two}] = snapshot(session).asks
    assert Session.answer(session, one, %{}) == {:error, :not_waiting}
    assert Session.answer(session, two, %{"to" => "two"}) == :ok

    assert [{false, ~s({"to":"two"})}, {true, "tool crashed: :killed"}] =
             Enum.sort(results(collect_until(:turn_end)))
  end

  @tag :capture_log
  test "requests must be JSON objects of at most 64 KiB", %{core: core} do
    start(core, "ask_bad")
    events = collect_until(:turn_end)
    assert of_type(events, :ask) == []
    assert results(events) == [{true, "an ask request is a JSON object of at most 64 KiB"}]

    Process.put(:helyx_call, %{core: core, session_id: "s1", call_id: "c1", tool: "ask"})
    test = self()

    # A session process that answers with the request.
    spawn_link(fn ->
      {:ok, _} = Registry.register(Helyx.Core.sessions_registry(core), "s1", nil)
      send(test, :registered)

      receive do
        {:"$gen_call", from, {:ask, :tool, "c1", "ask", request}} ->
          GenServer.reply(from, {:ok, request})
      end
    end)

    assert_receive :registered
    assert_raise ArgumentError, fn -> Helyx.Tool.ask(answer_of(65_537)) end
    assert Helyx.Tool.ask(answer_of(65_536)) == {:ok, answer_of(65_536)}
  end

  # Literals, which are on no process heap: a copy of the integer is the
  # only large term that the check could make (#744: `abs/1` copied the
  # magnitude of a negative one). The heap limit of 4,000 words is under the
  # 10,383 words of a copy, and about 2.5 times the 1,600 words that the
  # rest of the check takes (measured).
  @big 10 ** 200_000
  @negative_big -(10 ** 200_000)

  test "Input.json_object/2 enforces exact byte bounds and refuses huge integers cheaply" do
    shapes = [
      %{},
      %{"a" => [], "b" => %{}},
      %{"t" => "q\"\\\n\t\u0001é😀/", "n" => [-12, 0, 1.5, 1.0e300, -2.5e-7, true, false, nil]},
      %{"k\"ey" => %{"in" => [[], %{}, ["x", %{"y" => [1, [2, [3]]]}]]}},
      Map.new(1..40, &{"k#{&1}", &1}),
      %{"" => ""},
      %{"n" => [10 ** 100 - 1, -(10 ** 100 - 1)]}
    ]

    for value <- shapes do
      size = byte_size(JSON.encode!(value))
      assert Input.json_object(value, size) == :ok
      assert Input.json_object(value, size - 1) == :error
    end

    test = self()
    opts = [:monitor, max_heap_size: %{size: 4_000, kill: true, error_logger: false}]

    for check <- [
          fn -> Input.json_object(%{"n" => @big}, 16_384) end,
          fn -> Input.json_object(%{"n" => @negative_big}, 16_384) end
        ] do
      {pid, ref} = Process.spawn(fn -> send(test, {:checked, check.()}) end, opts)
      assert_receive {:checked, :error}
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    end
  end
end
