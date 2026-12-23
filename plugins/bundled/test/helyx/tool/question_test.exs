defmodule Helyx.Tool.QuestionTest do
  # The question tool: argument bounds, ask/answer round-trip, no-client fallback,
  # and invalid client answers (docs/features/question-tool.md).
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]

  alias Helyx.{Message, Session, Sessions}
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Tool.Question

  defp opt(label, desc \\ "it"), do: %{"label" => label, "description" => desc}

  defp item(fields \\ %{}) do
    base = %{"question" => "Which one?", "header" => "Pick", "options" => [opt("a"), opt("b")]}
    Map.merge(base, fields)
  end

  # Valid arguments pass validation and hit Helyx.Tool.ask/1, which raises outside a tool call.
  defp check(questions) do
    Question.run(%{"questions" => questions}, ".")
  rescue
    e in ArgumentError ->
      assert e.message == "context/0 runs only in a tool call"
      :passes
  end

  # Runs one question call: answers with `action`, aborts (`:abort`), or runs with no client.
  defp ask_q(core, questions, action \\ :no_client) do
    model = "q_#{System.unique_integer([:positive])}"
    call = %ToolCall{id: "q1", name: "question", arguments: %{"questions" => questions}}
    :ok = Fake.script(core, model, [[call], ["Done."]])
    {:ok, session} = Session.start(core, model: "fake/#{model}")
    opts = if action == :no_client, do: [], else: [answers: true]
    {:ok, _snapshot, ref} = Session.subscribe(session, opts)
    :ok = Session.prompt(session, "go")
    ask = handle_ask(session, action)
    events = collect_until(:turn_end)
    Process.demonitor(ref, [:flush])
    :ok = Sessions.stop(session)

    res =
      with [%{message: m}] <- of_type(events, :tool_execution_end),
           do: {m.is_error, Message.text(m)}

    {ask, res}
  end

  defp handle_ask(_session, :no_client), do: nil

  defp handle_ask(session, :abort) do
    [ask] = of_type(collect_until(:ask), :ask)
    :ok = Session.abort(session)
    ask
  end

  defp handle_ask(session, answer) do
    [ask] = of_type(collect_until(:ask), :ask)
    assert Session.answer(session, ask.ask_id, answer) == :ok
    ask
  end

  test "validates questions, options, byte/char bounds, and required keys" do
    dup = &String.duplicate/2
    four = for label <- ~w(a b c d), do: opt(label)
    opt_err = "options must be a list of 2 to 4 items"
    q = &[item(&1)]
    bad_opt = &[item(%{"options" => [opt("a"), &1]})]

    # Min (1) and max (4) items, packing ASCII/UTF-8 byte, char, option, and multi_select bounds.
    assert check([item()]) == :passes

    assert check([
             item(%{
               "question" => dup.("a", 1_000),
               "header" => dup.("a", 12),
               "options" => four,
               "multi_select" => true
             }),
             item(%{
               "question" => dup.("é", 500),
               "header" => dup.("😀", 12),
               "options" => [opt(dup.("a", 60), dup.("é", 150)), opt("b", "")],
               "multi_select" => nil
             }),
             item(),
             item()
           ]) == :passes

    assert {:error, "questions is required"} = Question.run(%{}, ".")
    assert {:error, "questions must be a list"} = Question.run(%{"questions" => "one"}, ".")

    # Multibyte inputs prove bounds are measured in bytes (question/label) vs chars (header).
    for {questions, expected} <- [
          {[], "questions must be a list of 1 to 4 items"},
          {List.duplicate(item(), 5), "questions must be a list of 1 to 4 items"},
          {q.(%{"options" => [opt("a")]}), "questions[0].#{opt_err}"},
          {[item(), item(%{"options" => four ++ [opt("e")]})], "questions[1].#{opt_err}"},
          {q.(%{"options" => [opt("a"), opt("a")]}), "labels must differ"},
          {q.(%{"options" => "a, b"}), "options must be a list"},
          {q.(%{"question" => dup.("é", 500) <> "a"}), "1 to 1000 bytes"},
          {q.(%{"question" => ""}), "1 to 1000 bytes"},
          {q.(%{"question" => 1}), "question must be a string"},
          {q.(%{"header" => dup.("é", 13)}), "1 to 12 characters"},
          {q.(%{"header" => dup.("😀", 13)}), "1 to 48 bytes"},
          {q.(%{"header" => ""}), "1 to 48 bytes"},
          {bad_opt.(opt(dup.("é", 30) <> "a")), "questions[0].options[1]"},
          {bad_opt.(opt("")), "questions[0].options[1]"},
          {bad_opt.(opt("b", dup.("a", 301))), "questions[0].options[1]"},
          {bad_opt.(%{"label" => "b"}), "questions[0].options[1]"},
          {bad_opt.("b"), "questions[0].options[1]"},
          {q.(%{"multi_select" => "yes"}), "multi_select must be true or false"},
          {[Map.delete(item(), "header")], "header is required"},
          {["Which one?"], "questions[0] must be an object"}
        ] do
      assert {:error, text} = check(questions)
      assert text =~ expected
    end
  end

  test "handles max-size form, client answers, no-client fallback, and bad answers" do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake, Question]}, id: core)

    # Control bytes encode to 6 JSON bytes each; the largest form fits under ask/1's 65,536 cap.
    c = <<1>>
    opts = for x <- ~w(a b c d), do: opt(String.duplicate(c, 59) <> x, String.duplicate(c, 300))

    max_q = %{
      "question" => String.duplicate(c, 1_000),
      "header" => String.duplicate(c, 12),
      "options" => opts,
      "multi_select" => false
    }

    max_qs = List.duplicate(max_q, 4)
    {max_ask, _res} = ask_q(core, max_qs, :abort)
    assert max_ask.request == %{"kind" => "form", "text" => "4 questions", "questions" => max_qs}
    assert Helyx.UIBlock.envelope?(max_ask.request)
    size = byte_size(JSON.encode!(max_ask.request))
    assert size > 50_000 and size < 65_536

    # Multi-question round-trip strips extra keys and fills default multi_select.
    multi = item(%{"question" => "Which ones?", "multi_select" => true, "extra" => 1})

    ans = [
      %{"selected" => [], "other" => "neither"},
      %{"selected" => ["a", "b"], "other" => "and c"}
    ]

    {ask, res} = ask_q(core, [item(), multi], %{"answers" => ans})
    assert ask.tool == "question"

    assert ask.request == %{
             "kind" => "form",
             "text" => "2 questions",
             "questions" => [Map.put(item(), "multi_select", false), Map.delete(multi, "extra")]
           }

    assert res ==
             {false,
              "The user answered:\n\nQ: Which one?\nA: other: neither\n\n" <>
                "Q: Which ones?\nA: a, b; other: and c"}

    # Singular form uses "1 question" and omits "other" when nil.
    {ask, res} = ask_q(core, [item()], %{"answers" => [%{"selected" => ["a"]}]})
    assert %{"kind" => "form", "text" => "1 question"} = ask.request
    assert res == {false, "The user answered:\n\nQ: Which one?\nA: a"}

    # Without an answering client, the tool tells the model to decide.
    assert {nil,
            {false,
             "No user can answer in this run. Decide yourself, state the assumption in " <>
               "your answer, and go on."}} = ask_q(core, [item()])

    # Malformed client answers produce an error tool result.
    for bad <- [
          %{},
          %{"answers" => []},
          %{"answers" => [%{"selected" => ["c"]}]},
          %{"answers" => [%{"selected" => ["a", "b"]}]},
          %{"answers" => [%{"selected" => ["a", "a"]}]},
          %{"answers" => [%{"selected" => []}]},
          %{"answers" => [%{"selected" => [], "other" => ""}]},
          %{"answers" => [%{"selected" => "a"}]},
          %{"answers" => [%{"other" => "x"}]},
          %{"answers" => [%{"selected" => ["a"]}, %{"selected" => ["a"]}]}
        ] do
      assert {_ask, {true, "question: the answer of the client did not fit the questions"}} =
               ask_q(core, [item()], bad)
    end
  end
end
