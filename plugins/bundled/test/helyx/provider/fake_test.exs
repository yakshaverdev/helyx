defmodule Helyx.Provider.FakeTest do
  # Session seam: drive a session through its public API with the Fake
  # provider and assert only on the events a client would see.
  use ExUnit.Case, async: true

  import Helyx.Test.Events

  alias Helyx.Message
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Session

  defmodule Upcase do
    @behaviour Helyx.Tool
    def name, do: "upcase"
    def description, do: "Upcases text."
    def parameters, do: %{"type" => "object"}
    def run(%{"text" => text}, _cwd), do: {:ok, String.upcase(text)}
  end

  setup do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake, Upcase]})
    %{core: core}
  end

  defp start_session(core, model) do
    {:ok, session} = Session.start(core, model: model)
    {:ok, _, _} = Session.subscribe(session)
    session
  end

  defp run_turn(session, text) do
    :ok = Session.prompt(session, text)
    collect_until(:turn_end)
  end

  defp final_text(events), do: events |> messages() |> List.last() |> Message.text()

  test "echo emits ordered loop events and isolates concurrent sessions", %{core: core} do
    session = start_session(core, "fake/echo")
    events = run_turn(session, "hello there")

    assert Enum.map(events, & &1.type) ==
             ~w(turn_start message_start message_end message_start
                message_update message_update message_end turn_end)a

    assert Enum.map(events, & &1.seq) == Enum.to_list(1..8)
    assert Enum.all?(events, &(&1.session_id == session.id))
    assert [turn_id] = events |> Enum.map(& &1.turn_id) |> Enum.uniq()
    assert is_binary(turn_id)

    [_, user_ev, _, _, d1, d2, reply_ev | _] = events
    assert %Message{role: :user} = user_ev.data.message
    assert {d1.data.text_delta, d2.data.text_delta} == {"hello", " there"}
    assert %Message{role: :assistant, model: "fake/echo"} = reply_ev.data.message
    assert Message.text(reply_ev.data.message) == "hello there"

    {a, b} = {start_session(core, "fake/echo"), start_session(core, "fake/echo")}
    :ok = Session.prompt(a, "alpha")
    :ok = Session.prompt(b, "beta")

    both = collect_until(:turn_end) ++ collect_until(:turn_end)
    by_session = Enum.group_by(both, & &1.session_id)
    assert map_size(by_session) == 2

    for {s, text} <- [{a, "alpha"}, {b, "beta"}] do
      assert Enum.map(by_session[s.id], & &1.seq) == Enum.to_list(1..7), text
      assert final_text(by_session[s.id]) == text, text
    end
  end

  test "scripted replay, tool calls, unknown provider rejection, and error isolation",
       %{core: core} do
    :ok = Fake.script(core, "scripted", [["one"], ["two", " and", " three"]])
    session = start_session(core, "fake/scripted")

    first = run_turn(session, "first")
    assert final_text(first) == "one"
    second = run_turn(session, "second")
    assert final_text(second) == "two and three"
    assert hd(second).seq == length(first) + 1

    call = %ToolCall{id: "c1", name: "upcase", arguments: %{"text" => "hi"}}
    :ok = Fake.script(core, "caller", [["Calling.", call], ["Done."]])
    events = core |> start_session("fake/caller") |> run_turn("go")

    assert final_text(events) == "Done."
    assert [%{message: tool_end}] = of_type(events, :tool_execution_end)
    assert Message.text(tool_end) == "HI"
    assert [%{role: :user}, %{role: :assistant, stop_reason: :tool_use} | _] = messages(events)

    assert {:error, {:unknown_provider, "nope"}} = Session.start(core, model: "nope/x")

    :ok = Fake.script(core, "bad", [[42]])
    :ok = Fake.script(core, "good", [["fine"]])
    assert List.last(core |> start_session("fake/bad") |> run_turn("go")).data.outcome == :error
    assert final_text(core |> start_session("fake/good") |> run_turn("go")) == "fine"
  end
end
