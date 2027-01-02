defmodule Helyx.Transport.WebSocketAnswerTest do
  # The conformance client on asks: `ask` events, snapshot `asks` for
  # `answers: true`, `answer` responses, and error/size bounds.
  use ExUnit.Case, async: true

  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket
  alias Helyx.Transport.WebSocket.Ops

  @load_reductions 1_000_000
  @questions [
    %{
      "question" => "Which one?",
      "header" => "Pick",
      "options" => [
        %{"label" => "a", "description" => "it"},
        %{"label" => "b", "description" => "it"}
      ],
      "multi_select" => false
    }
  ]

  setup do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake, Helyx.Tool.Question]})
    port = WebSocket.port(start_supervised!({WebSocket, core: core, port: 0}))
    socket = Client.open(port)
    %{socket: socket, session: start_ask(core, socket, "ask"), port: port, core: core}
  end

  defp start_ask(core, sock, model) do
    call = %ToolCall{id: "q1", name: "question", arguments: %{"questions" => @questions}}
    :ok = Fake.script(core, model, [[call], ["Done."]])
    ok!(sock, "start", %{"cwd" => File.cwd!(), "model" => "fake/#{model}"})["session"]
  end

  defp ok!(sock, op, params) do
    assert %{"ok" => true, "result" => res} = Client.request(sock, "r", op, params)
    res
  end

  defp err!(sock, op, params, code) do
    assert %{"ok" => false, "error" => %{"code" => ^code}} =
             Client.request(sock, "r", op, params)
  end

  defp ans(s, ask_id, answer), do: %{"session" => s, "ask_id" => ask_id, "answer" => answer}

  defp open_sub(port, s, p \\ %{}) do
    sock = Client.open(port)
    {sock, ok!(sock, "subscribe", Map.put(p, "session", s))}
  end

  defp tool_content(sock, sub),
    do: event(sock, sub, "tool_execution_end")["data"]["message"]["content"]

  # Event of `type` on `sub`, skipping earlier frames.
  defp event(sock, sub, type) do
    case Client.recv(sock) do
      {:frame, %{"type" => "event", "sub" => ^sub, "event" => %{"type" => ^type} = ev}} -> ev
      {:frame, _other} -> event(sock, sub, type)
    end
  end

  test "ask lifecycle: answering, watcher/late snapshot, and no-answerer fallback",
       %{socket: driver, session: session, port: port, core: core} do
    # Subscribers use separate sockets: `Client.request/4` skips events before its reply.
    {client, %{"sub" => sub}} = open_sub(port, session, %{"answers" => true})
    {watcher, %{"sub" => watch}} = open_sub(port, session)
    ok!(driver, "prompt", %{"session" => session, "text" => "go"})
    assert %{"ask_id" => id, "execution_id" => exec_id} = ask = event(client, sub, "ask")["data"]
    assert is_binary(exec_id) and exec_id != ""

    assert ask == %{
             "ask_id" => id,
             "call_id" => "q1",
             "execution_id" => exec_id,
             "tool" => "question",
             "request" => %{"kind" => "form", "text" => "1 question", "questions" => @questions}
           }

    assert event(watcher, watch, "ask")["data"] == ask
    {late, %{"snapshot" => %{"asks" => [^ask]}}} = open_sub(port, session)

    selected = %{"answers" => [%{"selected" => ["b"]}]}
    err!(driver, "answer", ans(session, "q1", selected), "not_waiting")
    assert ok!(driver, "answer", ans(session, id, selected)) == %{}
    err!(driver, "answer", ans(session, id, selected), "not_waiting")

    ended = %{"ask_id" => id, "outcome" => "answered"}
    assert event(client, sub, "ask_end")["data"] == ended
    assert event(watcher, watch, "ask_end")["data"] == ended
    assert [%{"text" => "The user answered:\n\nQ: Which one?\nA: b"}] = tool_content(client, sub)
    Enum.each([client, watcher, late], &:gen_tcp.close/1)
    ok!(driver, "stop", %{"session" => session})

    # With no subscriber offering answers, the tool tells the model to decide.
    s2 = start_ask(core, driver, "no_ans")
    {observer, %{"sub" => sub2}} = open_sub(port, s2, %{"answers" => false})
    ok!(driver, "prompt", %{"session" => s2, "text" => "go"})
    assert [%{"text" => "No user can answer in this run." <> _}] = tool_content(observer, sub2)
    :gen_tcp.close(observer)
  end

  test "answer/subscribe validation errors and oversized answer bound",
       %{socket: socket, session: session, core: core} do
    dup = &String.duplicate("a", &1)

    cases = [
      {"answer", ans(session, "q1", %{"t" => dup.(16_377)}), "invalid_answer"},
      {"answer", ans(session, "q1", "text"), "bad_params"},
      {"answer", ans(session, "q1", [1]), "bad_params"},
      {"answer", ans(session, "q1", nil), "bad_params"},
      {"answer", ans(session, "q1", %{"t" => dup.(16_376)}), "not_waiting"},
      {"answer", ans(session, 1, %{}), "bad_params"},
      {"answer", %{"session" => session, "ask_id" => "q1"}, "bad_params"},
      {"answer", %{"session" => session, "call_id" => "q1", "answer" => %{}}, "bad_params"},
      {"subscribe", %{"session" => session, "answers" => 1}, "bad_params"},
      {"answer", ans("nosuchsessi0", "q1", %{}), "session_not_found"}
    ]

    for {op, params, code} <- cases, do: err!(socket, op, params, code)

    # A 25 MiB answer is rejected before spawning a worker so its closure holds only the error.
    big = %{"l" => List.duplicate(%{"a" => 0}, 3_276_800)}
    {:reductions, before} = Process.info(self(), :reductions)
    {:ok, call} = Ops.check(core, "answer", ans(session, "k", big))
    {:reductions, later} = Process.info(self(), :reductions)
    assert :erts_debug.flat_size(call) < 100
    assert call.() == {:error, :invalid_answer}
    # Walk stops past 16 KiB (~90k-410k reductions vs ~200M for a full walk).
    assert later - before < @load_reductions
  end
end
