defmodule Helyx.Client.Wire.DecodeTest do
  use ExUnit.Case, async: true

  alias Helyx.Client.Wire.Decode
  alias Helyx.{Event, Message, Usage}
  alias Helyx.Message.{Text, Thinking, ToolCall}
  alias Helyx.Session.{Snapshot, Totals}
  alias Helyx.Sessions.Summary
  alias Helyx.Transport.WebSocket.{Frame, Wire}

  @call %ToolCall{id: "c1", name: "bash", arguments: %{"command" => "ls", "n" => [1, 2.5]}}
  @usage %Usage{
    input: 1,
    output: 2,
    cache_read: 3,
    cache_write: 4,
    cost: 0.5,
    cost_kind: :list,
    context_tokens: 10,
    context_window: 100
  }
  @queue %{steers: 1, follow_ups: 2, running: 3, held: 4, waiting: 5}
  @ask %{ask_id: "k1", call_id: "c1", tool: "question", request: %{"questions" => [%{"a" => 1}]}}

  defp user(text), do: Message.user(text, %{kind: :user, id: nil})

  defp assistant do
    %Message{
      role: :assistant,
      id: "a1",
      content: [%Text{text: "é"}, %Thinking{thinking: "t"}, @call],
      model: "fake/echo",
      stop_reason: :tool_use,
      usage: @usage
    }
  end

  defp partial, do: %Message{role: :assistant, id: "a2", content: [%Text{text: "par"}]}
  defp result, do: %{Message.tool_result(@call, {:error, "no"}) | id: "r1"}

  defp event(type, data, turn_id \\ "t1") do
    %Event{type: type, session_id: "s1", instance_id: "i1", turn_id: turn_id, seq: 7, data: data}
  end

  # Exercise the real outbound frame path (`Frame.encode/1` + `Frame.decode/3` `:outbound`).
  defp wire(value) do
    {tag, %{"v" => decoded}} =
      %{"type" => "x", "v" => value}
      |> Frame.encode()
      |> Enum.reduce({:more, nil}, fn chunk, {:more, parts} ->
        Frame.decode(IO.iodata_to_binary(chunk), parts, :outbound)
      end)

    assert tag in [:frame, :joined]
    decoded
  end

  defp wire_event(ev), do: wire(Wire.event(ev))
  defp ok_res(result), do: %{"ok" => true, "result" => result}

  defp subscribe(snap),
    do:
      Decode.result("subscribe", ok_res(%{"sub" => "1", "snapshot" => wire(Wire.snapshot(snap))}))

  defp message_end(msg, fields) do
    ev = wire_event(event(:message_end, %{message: msg}))
    update_in(ev, ["data", "message"], &Map.merge(&1, fields))
  end

  defp snapshot_of(messages) do
    %Snapshot{
      instance_id: "i1",
      seq: 0,
      messages: messages,
      turn: nil,
      model: "fake/echo",
      queue: @queue,
      persisting: true,
      usage: %Totals{},
      context: nil
    }
  end

  test "round-trips Core events, defaults, and ignores unknown event types and keys" do
    bare_user = %Message{role: :user, id: "u1", content: [%Text{text: "hi"}]}

    events = [
      event(:turn_start, %{}),
      event(:turn_start, %{origin: :provider}),
      event(:turn_start, %{origin: :compaction}),
      event(:message_start, %{message: user("hi")}),
      event(:message_start, %{message: Message.user("p", %{kind: :product, id: "job-1"})}),
      event(:message_start, %{message: Message.user("h", %{kind: :hook, id: "Acme.Hook"})}),
      event(:message_update, %{text_delta: "a"}),
      event(:message_update, %{thinking_delta: "b"}),
      event(:message_update, %{tool_call: @call}),
      event(:message_end, %{message: assistant()}),
      event(:message_end, %{message: %{partial() | stop_reason: :aborted}, error: :aborted}),
      event(:message_end, %{message: %{partial() | stop_reason: :error}, error: "aborted"}),
      event(:message_end, %{message: bare_user}),
      event(:message_end, %{message: %{assistant() | usage: %Usage{}}}),
      event(:message_end, %{message: %{partial() | model: nil}}),
      event(:tool_execution_end, %{message: result()}),
      event(:turn_end, %{outcome: :done}),
      event(:turn_end, %{outcome: :aborted}),
      event(:turn_end, %{outcome: :error, error: "boom"}),
      event(:queue_update, @queue, nil),
      event(:queue_dropped, %{messages: [user("q1")]}, nil),
      event(:model_change, %{model: "fake/echo"}, nil),
      event(:resume_id, %{provider: "claude", resume_id: "r", lost: true, cut: 2}),
      event(:steer_unconfirmed, %{message: user("s1")}),
      event(:compaction, %{trigger: :auto, tokens_before: nil, tokens_after: 5}),
      event(:compaction, %{trigger: :manual, tokens_before: 9, tokens_after: nil}),
      event(:notice, %{text: "n"}),
      event(:ask, @ask),
      event(:ask_end, %{ask_id: "k1", outcome: :answered}),
      event(:ask_end, %{ask_id: "k1", outcome: :ended}),
      event(:tools_change, %{activated: ["fs__read", "fs__write"]}),
      event(:tools_change, %{activated: []}, nil)
    ]

    for ev <- events, do: assert(Decode.event(wire_event(ev)) == {:ok, ev}, inspect(ev.type))

    notice = wire_event(event(:notice, %{text: "n"}))
    assert Decode.event(%{notice | "type" => "future"}) == {:ok, nil}
    extra = notice |> Map.put("x", 1) |> put_in(["data", "y"], [1])
    assert Decode.event(extra) == {:ok, event(:notice, %{text: "n"})}
  end

  test "rejects malformed events and strict message schema violations" do
    start = wire_event(event(:message_start, %{message: user("hi")}))
    update = wire_event(event(:message_update, %{text_delta: "a"}))
    turn_end = wire_event(event(:turn_end, %{outcome: :done}))
    u = wire(Wire.value(@usage))

    broken_events = [
      %{start | "data" => %{}},
      put_in(start, ["data", "message", "role"], "system"),
      put_in(start, ["data", "message", "id"], 1),
      put_in(update, ["data", "thinking_delta"], "b"),
      put_in(update, ["data", "text_delta"], 1),
      put_in(turn_end, ["data", "outcome"], "maybe"),
      %{turn_end | "seq" => -1},
      %{turn_end | "data" => []},
      wire_event(event(:tool_execution_end, %{message: assistant()})),
      wire_event(event(:queue_dropped, %{messages: [partial()]})),
      wire_event(event(:steer_unconfirmed, %{message: result()})),
      Map.delete(turn_end, "instance_id"),
      "event"
    ]

    bad_content = [
      %{},
      "text",
      [%{"type" => "image", "data" => ""}],
      [%{"type" => "text", "text" => 1}]
    ]

    bad_usage = [
      "bad",
      %{},
      %{"input" => 1, "output" => 2, "cache_read" => 3},
      %{"input" => -1, "output" => 2, "cache_read" => 3, "cache_write" => 4},
      %{u | "cost_kind" => "free"},
      %{u | "cost" => -1},
      %{u | "context_window" => 1.5}
    ]

    bad_fields = [
      {"content", bad_content},
      {"usage", bad_usage},
      {"stop_reason", [42, "done"]},
      {"model", [1]},
      {"tool_name", [false]},
      {"is_error", ["no"]},
      {"origin", [%{"kind" => "user", "id" => 1}]}
    ]

    for broken <- broken_events, do: assert(Decode.event(broken) == :error, inspect(broken))

    for {key, vals} <- bad_fields, val <- vals do
      assert Decode.event(message_end(assistant(), %{key => val})) == :error, inspect({key, val})
    end

    for origin <- [%{"kind" => "robot", "id" => nil}, %{"kind" => "user"}, "user"] do
      assert Decode.event(message_end(user("hi"), %{"origin" => origin})) == :error
    end
  end

  test "decodes operation results and errors and rejects invalid result shapes" do
    err = &%{"ok" => false, "error" => %{"code" => &1, "text" => "the text"}}
    summary = %Summary{id: "s1", cwd: "/w", model: "fake/echo", mtime: 5, prompt: "hi"}
    replay = [event(:notice, %{text: "n"})]
    future = %{wire_event(event(:notice, %{text: "f"})) | "type" => "future"}
    live = %{id: "s1", instance_id: "i1", cwd: "/w", model: "fake/echo", status: :running}
    wire_live = %{live | status: "running"}

    for {op, res, expected} <- [
          {"steer", ok_res(%{}), :ok},
          {"abort", ok_res(%{"x" => 1}), :ok},
          {"stop", ok_res(%{}), :ok},
          {"start", ok_res(%{"session" => "s1"}), {:ok, "s1"}},
          {"resume", ok_res(%{"session" => "s1"}), {:ok, "s1"}},
          {"sessions.saved",
           ok_res(%{"items" => [wire(Map.from_struct(summary))], "next" => "n"}),
           {:ok, [summary], "n"}},
          {"sessions.saved", ok_res(%{"items" => [], "next" => nil}), {:ok, [], nil}},
          {"sessions.live", ok_res(%{"sessions" => [wire(wire_live)]}), {:ok, [live]}},
          {"sessions.live", ok_res(%{"sessions" => []}), {:ok, []}},
          {"subscribe", ok_res(%{"sub" => "2", "replay" => [wire_event(hd(replay)), future]}),
           {:ok, {:replay, replay}, "2"}}
        ] do
      assert Decode.result(op, res) == {:ok, expected}, op
    end

    for {op, code} <- [
          {"set_model", :unknown_provider},
          {"set_model", :invalid_model_ref},
          {"start", :start_failed}
        ] do
      assert Decode.result(op, err.(Atom.to_string(code))) ==
               {:ok, {:error, {code, "the text"}}},
             "#{op}/#{code}"
    end

    # Atom error codes including Hub codes (protocols 6 and 7).
    for {op, code} <- [
          {"steer", :queue_full},
          {"answer", :not_waiting},
          {"steer", :forbidden},
          {"steer", :too_many_records},
          {"steer", :too_many_projects},
          {"steer", :unknown_project},
          {"steer", :unknown_token},
          {"steer", :too_many_schedules},
          {"steer", :unknown_schedule}
        ] do
      assert Decode.result(op, err.(Atom.to_string(code))) == {:ok, {:error, code}},
             "#{op}/#{code}"
    end

    snap =
      wire(Wire.snapshot(%{snapshot_of([]) | turn: %{id: "t1", partial: nil, elapsed_ms: 0}}))

    sub_res = &ok_res(%{"sub" => "1", "snapshot" => &1})

    for {op, res} <- [
          {"steer", err.("no_such_code")},
          {"start", ok_res(%{})},
          {"subscribe", ok_res(%{"sub" => 2, "replay" => []})},
          {"subscribe", ok_res(%{"sub" => "1", "replay" => %{}})},
          {"sessions.saved", ok_res(%{"items" => [%{"id" => "s1"}], "next" => nil})},
          {"sessions.saved", ok_res(%{"items" => %{}, "next" => nil})},
          {"sessions.live", ok_res(%{})},
          {"sessions.live", ok_res(%{"sessions" => [Map.delete(wire_live, :cwd)]})},
          {"sessions.live", ok_res(%{"sessions" => [%{wire_live | status: "gone"}]})},
          {"steer", %{"ok" => true, "result" => []}},
          {"steer", %{"ok" => "yes"}}
        ] do
      assert Decode.result(op, res) == :error, inspect({op, res})
    end

    for key <- ["messages", "asks", "activated"] do
      assert Decode.result("subscribe", sub_res.(%{snap | key => %{}})) == :error, key
    end

    for bad_partial <- [false, wire(Wire.value(user("hi"))), "partial"] do
      bad_snap = put_in(snap["turn"]["partial"], bad_partial)
      assert Decode.result("subscribe", sub_res.(bad_snap)) == :error, inspect(bad_partial)
    end
  end

  test "decodes snapshots and normalizes values past Core bounds" do
    snap_usage = %Totals{
      input: 1,
      output: 2,
      cache_read: 3,
      cache_write: 4,
      cost: 0.5,
      unknown: true
    }

    snapshot = %{
      snapshot_of([user("hi"), assistant(), result()])
      | seq: 3,
        turn: %{id: "t1", partial: partial(), elapsed_ms: 12},
        persisting: false,
        usage: snap_usage,
        context: %{tokens: 10, window: 100, model: "m", bytes: 4},
        asks: [@ask],
        activated: ["fs__read"]
    }

    empty = %{snapshot | messages: [], turn: nil, context: nil, asks: [], activated: []}
    at = %{snapshot_of([]) | usage: %Totals{cost: 1.0e300}}
    big = 10 ** 1_023

    usage = %{@usage | cost: 1.0e12, cost_kind: :billed}
    costly = [%{assistant() | id: "a1", usage: usage}, %{assistant() | id: "a3", usage: usage}]
    {totals, context} = Totals.of(costly)
    assert totals.cost == 2.0e12

    huge = %{
      at
      | usage: %Totals{input: big, output: big, cache_read: big, cache_write: 0, cost: nil},
        context: %{tokens: big, window: 1, model: "fake/echo", bytes: big}
    }

    for snap <- [
          snapshot,
          empty,
          %{snapshot | turn: %{id: "t1", partial: nil, elapsed_ms: 0}},
          %{snapshot_of(costly) | usage: totals, context: context},
          at,
          %{at | usage: %Totals{cost: trunc(1.0e300)}},
          huge,
          %{at | model: "no-slash"},
          snapshot_of([result()]),
          snapshot_of([assistant(), result()])
        ] do
      assert subscribe(snap) == {:ok, {:ok, snap, "1"}}
    end

    # Costs past the float cap clamp to 1.0e300; window 0 normalizes to nil.
    <<bits::64>> = <<1.0e300::float>>
    <<over::float>> = <<bits + 1::64>>
    <<largest::float>> = <<0x7FEFFFFFFFFFFFFF::64>>

    for cost <- [over, largest, trunc(1.0e300) + 1, big] do
      assert subscribe(%{at | usage: %Totals{cost: cost}}) == {:ok, {:ok, at, "1"}}, inspect(cost)
    end

    windowless = %{at | context: %{tokens: 1, window: nil, model: "fake/echo", bytes: 0}}
    zero = %{windowless | context: %{windowless.context | window: 0}}
    assert subscribe(zero) == {:ok, {:ok, windowless, "1"}}
  end

  test "decodes events past Core bounds, truncates notice texts, and falls back to unknown usage" do
    long = String.duplicate("é", 3_000)
    cut = Helyx.Reason.text(long)
    assert byte_size(cut) == 4_000

    for {type, data, path} <- [
          {:turn_end, %{outcome: :error, error: long}, [:error]},
          {:notice, %{text: long}, [:text]},
          {:resume_id, %{provider: long, resume_id: "r", lost: true, cut: 0}, [:provider]}
        ] do
      assert {:ok, %Event{data: decoded}} = Decode.event(wire_event(event(type, data)))
      assert get_in(decoded, path) == cut, inspect(type)
    end

    err = %{"kind" => "failed", "text" => long}
    failed = put_in(message_end(assistant(), %{}), ["data", "error"], err)
    assert {:ok, %Event{data: %{error: ^cut}}} = Decode.event(failed)

    big = 10 ** 1_023

    for args <- [%{"n" => 10 ** 100 - 1}, %{"n" => [10 ** 100]}, %{"n" => big}] do
      ev = event(:message_update, %{tool_call: %{@call | arguments: args}})
      assert Decode.event(wire_event(ev)) == {:ok, ev}
    end

    comp = event(:compaction, %{trigger: :auto, tokens_before: big, tokens_after: big})
    assert Decode.event(wire_event(comp)) == {:ok, comp}

    # Origins Core does not emit are dropped.
    for {msg, origin} <- [
          {user("hi"), %{"kind" => "product", "id" => ""}},
          {user("hi"), %{"kind" => "user", "id" => "u"}},
          {assistant(), %{"kind" => "user", "id" => nil}},
          {result(), %{"kind" => "product", "id" => "p"}}
        ] do
      assert {:ok, %Event{data: %{message: decoded}}} =
               Decode.event(message_end(msg, %{"origin" => origin}))

      assert decoded.origin == nil, inspect({msg.role, origin})
    end

    blocks = List.duplicate(%Text{text: "t"}, 1_026) ++ [%{@call | id: "c9"}]
    many = %{assistant() | content: blocks}
    assert Decode.event(message_end(many, %{})) == {:ok, event(:message_end, %{message: many})}

    no_call_id = event(:tool_execution_end, %{message: %{result() | tool_call_id: nil}})
    assert Decode.event(wire_event(no_call_id)) == {:ok, no_call_id}

    long_models = [
      "a model\e[2J" <> String.duplicate("m", 500),
      "p/" <> String.duplicate("m", 255)
    ]

    for model <- long_models ++ ["p/a b", "no-slash", ""] do
      ev = event(:model_change, %{model: model}, nil)
      assert Decode.event(wire_event(ev)) == {:ok, ev}, inspect(model)
    end

    # Tool result text past max_result_bytes gets truncated once.
    at = String.duplicate("é", div(Message.max_result_bytes(), 2))
    tool_ev = &event(:tool_execution_end, %{message: %{result() | content: [%Text{text: &1}]}})
    assert Decode.event(wire_event(tool_ev.(at))) == {:ok, tool_ev.(at)}
    cut_res = Message.cut_result(at <> "x")
    assert Decode.event(wire_event(tool_ev.(at <> "x"))) == {:ok, tool_ev.(cut_res)}
    assert cut_res =~ ~r/\A\[cut to \d+ of 65537 bytes/

    # Usages outside Core bounds decode to the unknown %Usage{}.
    u = wire(Wire.value(@usage))
    unknown = event(:message_end, %{message: %{assistant() | usage: %Usage{}}})

    bad_usages =
      [Map.delete(u, "cost_kind"), Map.delete(u, "cost")] ++
        for {k, v} <- [
              {"input", 10 ** 16},
              {"context_tokens", 2 ** 64},
              {"cost", 1.0e13},
              {"context_window", 0}
            ],
            do: %{u | k => v}

    for bad <- bad_usages do
      assert Decode.event(message_end(assistant(), %{"usage" => bad})) == {:ok, unknown},
             inspect(bad)
    end
  end
end
