defmodule Helyx.Session.TranscriptTest do
  use ExUnit.Case, async: true

  alias Helyx.Message
  alias Helyx.Session.Transcript

  # The session stopped while the call ran.
  @interrupted "The session stopped while this tool call ran, and its result was lost. " <>
                 "The call may have run in full, in part, or not at all. " <>
                 "Check its effects before you repeat it."

  defp call(id), do: %Message.ToolCall{id: id, name: "read", arguments: %{}}

  defp assistant(content, model \\ "claude-code/sonnet"),
    do: %Message{role: :assistant, id: "m", content: content, model: model}

  defp result(id), do: Message.tool_result(call(id), {:ok, "done"})
  defp with_exec(msg, place \\ 0), do: %{msg | execution_id: "m:#{place}"}

  # Its id is derived from the assistant message "m" and the place of the call.
  defp interrupted(id, place \\ 0),
    do: %{
      Message.tool_result(call(id), {:error, @interrupted})
      | id: "m:#{place}",
        execution_id: "m:#{place}"
    }

  defp used(cost),
    do: %{assistant([]) | usage: %Helyx.Usage{input: 1, cost: cost, cost_kind: cost && :list}}

  defp ids(label), do: %{"claude-code" => label}

  defp resume(transcript, resume_ids),
    do: Transcript.resume(transcript, resume_ids, "claude-code")

  defp resumable(transcript, resume_ids),
    do: Transcript.resumable(transcript, resume_ids, "claude-code")

  test "open_calls/1 returns unanswered calls of the trailing assistant message in order" do
    cases = [
      {"empty", [], []},
      {"unanswered in call order",
       [Message.user("hi"), assistant([call("a"), call("b"), call("c")]), result("b")],
       [call("a"), call("c")]},
      {"answers first duplicate id, ignores stray",
       [assistant([call("a"), call("a")]), result("a"), result("x")], [call("a")]},
      {"only last assistant", [assistant([call("a")]), assistant([call("b")])], [call("b")]},
      {"none after user", [assistant([call("a")]), Message.user("next")], []}
    ]

    for {label, transcript, expected} <- cases do
      actual = Transcript.open_calls(transcript)
      assert actual == expected, "#{label}: got #{inspect(actual)}"
    end
  end

  test "repair/1 synthesizes interrupted results, drops orphans, and is idempotent" do
    u_hi = Message.user("hi")
    u_next = Message.user("next")
    a1 = assistant([call("a")])
    ab = assistant([call("a"), call("b")])
    aborted = Message.tool_result(call("a"), {:error, "aborted"})
    clean = [u_hi, a1, result("a"), assistant([])]
    # A stored aborted result of a user abort stays aborted.
    kept_aborted = [a1, aborted, u_next]
    reused = [a1, result("a"), a1, u_next, a1, result("a")]

    orphans =
      [result("x"), u_hi, ab, result("x"), result("a"), result("a"), result("b")] ++
        [u_next, result("b")]

    cases = [
      {"empty", [], []},
      {"no open calls", clean, [u_hi, a1, with_exec(result("a")), assistant([])]},
      {"stored aborted stays", kept_aborted, [a1, with_exec(aborted), u_next]},
      {"unanswered before user", [a1, u_next, assistant([])],
       [a1, interrupted("a"), u_next, assistant([])]},
      {"late result after user dropped", [a1, u_next, result("a")],
       [a1, interrupted("a"), u_next]},
      {"unknown, duplicate, and leading/trailing orphans dropped", orphans,
       [u_hi, ab, with_exec(result("a"), 0), with_exec(result("b"), 1), u_next]},
      {"one of two answered puts interrupted after answered", [ab, result("b"), u_next],
       [ab, with_exec(result("b"), 1), interrupted("a", 0), u_next]},
      {"reused call id answered only after its own message", reused,
       [a1, with_exec(result("a")), a1, interrupted("a"), u_next, a1, with_exec(result("a"))]},
      {"trailing open calls answered at end", [u_hi, ab],
       [u_hi, ab, interrupted("a", 0), interrupted("b", 1)]}
    ]

    for {label, transcript, expected} <- cases do
      repaired = Transcript.repair(transcript)
      assert repaired == expected, "#{label}: got #{inspect(repaired)}"
      assert Transcript.repair(repaired) == repaired, "#{label}: not idempotent"
      assert Transcript.open_calls(repaired) == [], "#{label}: open calls remain"
    end

    # A call id that repeats in one message gets one derived id for each place.
    repeated = [%{assistant([call("a"), call("b"), call("a")]) | id: "Xy"}, result("a")]

    assert [
             _assistant,
             %Message{execution_id: "Xy:0"},
             %Message{id: "Xy:1", execution_id: "Xy:1"},
             %Message{id: "Xy:2", execution_id: "Xy:2"}
           ] = Transcript.repair(repeated)
  end

  test "resume/3 sums usages, tracks unknown cost on uncut/cut turns, and handles switches" do
    ids0 = ids({"h1", 0, nil})
    u_a = Message.user("a")
    cut = %{assistant([%Message.Text{text: "so far"}]) | stop_reason: :aborted}
    cut_call = %{assistant([call("c1")]) | stop_reason: :tool_use}
    aborted = Message.tool_result(call("c1"), {:error, "aborted"})
    compacted = ids({"h1", 0, 2})

    # Sums since resume id; a message with no usage adds nothing.
    transcript = [used(0.5), u_a, used(0.1), assistant([]), used(0.2)]

    assert {"h1", %Helyx.Usage{input: 2, cost_kind: :list} = usage} =
             resume(transcript, ids({"h1", 1, nil}))

    assert_in_delta usage.cost, 0.3, 1.0e-12

    # Unknown cost makes sum cost nil; no usage gives nil; no resume id gives {nil, nil}.
    assert {"h1", %Helyx.Usage{cost: nil}} = resume([used(0.1), used(nil)], ids0)
    assert resume([used(0.1)], ids({"h1", 1, 1})) == {"h1", nil}
    assert resume([used(0.1)], %{}) == {nil, nil}

    # A turn with no `done` has no assistant usage after its last user message:
    # the sum's cost becomes nil while its tokens stay.
    for {label, msgs, resume_ids} <- [
          {"aborted after compaction", [used(0.1), u_a, cut], compacted},
          {"error after compaction", [used(0.1), u_a, %{cut | stop_reason: :error}], compacted},
          {"aborted tool call", [used(0.1), u_a, cut_call, aborted], ids0},
          {"trailing user", [used(0.1), u_a], ids0}
        ] do
      actual = resume(msgs, resume_ids)

      assert match?({"h1", %Helyx.Usage{input: 1, cost: nil, cost_kind: nil}}, actual),
             "#{label}: got #{inspect(actual)}"
    end

    assert resume([used(0.1), u_a], ids({"h1", 1, 1})) == {"h1", %Helyx.Usage{}}

    # A done with a usage after the cut turn makes the cost known again.
    recovered = [used(0.1), u_a, cut_call, aborted, Message.user("b"), used(0.2)]
    assert {"h1", usage} = resume(recovered, ids0)
    assert_in_delta usage.cost, 0.3, 1.0e-12

    # After another provider, the sum starts at the new resume id.
    other = %{used(0.4) | model: "fake/echo"}

    assert {"h2", %Helyx.Usage{cost: 0.1}} =
             resume([used(0.5), other, used(0.1)], ids({"h2", 2, nil}))
  end

  test "resumable/3 checks last provider, cut/open-call repair, and compaction boundaries" do
    u_a = Message.user("a")
    base = [u_a, assistant([])]
    ids0 = ids({"h1", 0, nil})
    assert resumable(base, ids0) == {"h1", 0, nil}

    for {label, transcript, sessions} <- [
          {"no session", base, %{}},
          {"before session answered", base, ids({"h1", 1, nil})},
          {"after another provider", base ++ [assistant([], "fake/echo")], ids0},
          {"aborted last assistant", base ++ [%{assistant([]) | stop_reason: :aborted}], ids0},
          {"errored last assistant", base ++ [%{assistant([]) | stop_reason: :error}], ids0},
          {"assistant with no model", [assistant([], nil)], ids0}
        ] do
      actual = resumable(transcript, sessions)
      assert actual == nil, "#{label}: got #{inspect(actual)}"
    end

    file = [u_a, %{assistant([call("c1"), call("c2")]) | stop_reason: :tool_use}]
    answered = file ++ [result("c1")]
    repaired = Transcript.repair(answered)
    compacted = Transcript.compacted(ids0, "claude-code", 1)

    # The provider got the answered result; a crash kept the other from it.
    assert {"h1", _, _} = resumable(answered, ids0)
    assert resumable(repaired, ids0) == nil
    assert resumable(Transcript.repair(file), ids0) == nil
    assert resumable(Transcript.repair(answered ++ [Message.user("b")]), ids0) == nil

    # A compaction under the id does not give the provider the result.
    assert {"h1", _, _} = resumable(answered, compacted)
    assert resumable(repaired, compacted) == nil

    # A fresh start compacted, a stored `aborted` result, and a fresh answer all resume.
    assert {"h2", _, _} = resumable(repaired, ids({"h2", 1, 1}))
    aborted = answered ++ [Message.tool_result(call("c2"), {:error, "aborted"})]
    assert {"h1", _, _} = resumable(aborted, ids0)
    fresh = repaired ++ [Message.user("b"), assistant([])]
    assert {"h2", _, _} = resumable(fresh, ids({"h2", 1, nil}))

    # Compaction with no assistant message after it resumes; another provider still blocks.
    cut = [u_a, %{assistant([]) | stop_reason: :aborted}]
    at_two = Transcript.compacted(ids0, "claude-code", 2)
    assert resumable(cut, at_two) == nil
    at_one = Transcript.compacted(at_two, "claude-code", 1)
    assert {"h1", _, _} = resumable(cut, at_one)
    assert resumable(cut ++ [List.last(cut)], at_one) == nil
    assert Transcript.compacted(%{}, "claude-code", 1) == %{}
    assert resumable([u_a, assistant([], "fake/echo")], at_one) == nil
  end

  # The label stands at a place in the session file. The repair inserts
  # and drops tool results, so a count of all messages would need a shift,
  # but the count of the assistant messages before the label holds. The
  # reference is the old rule on the file, where its count needed no
  # shift: drop the messages before the label's place, then take the last
  # assistant message, from the provider and not cut. Empty files and
  # replies with no tool call are generated too. ExUnit seeds `:rand` per
  # test, so `mix test --seed` repeats a failure. A call of the last
  # assistant message with no result in the file gets an interrupted
  # result at the repair, so no id resumes.
  test "resumable/3 on random transcripts matches the label's place in the file" do
    for _round <- 1..2000 do
      file = for _ <- 1..Enum.random(0..12)//1, do: random_message()
      place = Enum.random(0..length(file))
      before = Transcript.assistant_count(Enum.take(file, place))
      session_ids = ids({"h1", before, nil})
      actual = resumable(Transcript.repair(file), session_ids)
      expected = if expected_resume(file, place), do: session_ids["claude-code"]

      assert actual == expected,
             "file: #{inspect(file)}, place: #{place}, got: #{inspect(actual)}"
    end
  end

  defp random_message do
    case Enum.random([:user, :assistant, :assistant, :result, :result]) do
      :user ->
        Message.user("u")

      :result ->
        result(Enum.random(["a", "b", "x"]))

      :assistant ->
        calls = for _ <- 1..Enum.random(0..2)//1, do: call(Enum.random(["a", "b"]))
        model = Enum.random(["claude-code/sonnet", "fake/echo", nil])
        stop = Enum.random([nil, :end_turn, :tool_use, :aborted, :error])
        %{assistant(calls, model) | stop_reason: stop}
    end
  end

  defp expected_resume(file, place) do
    last =
      file
      |> Enum.drop(place)
      |> Enum.filter(&match?(%Message{role: :assistant}, &1))
      |> List.last()

    case last do
      %Message{model: "claude-code/" <> _, stop_reason: stop}
      when stop not in [:aborted, :error] ->
        if open_call?(file), do: nil, else: "h1"

      _other ->
        nil
    end
  end

  # A call of the last assistant message of the file has no result in the
  # results right after it: more calls than results of one id.
  defp open_call?(file) do
    {after_last, [%Message{content: calls} | _]} =
      file |> Enum.reverse() |> Enum.split_while(&(not match?(%Message{role: :assistant}, &1)))

    results = after_last |> Enum.reverse() |> Enum.take_while(&(&1.role == :tool_result))
    ids = for %Message.ToolCall{id: id} <- calls, do: id

    Enum.any?(ids, fn id ->
      Enum.count(ids, &(&1 == id)) > Enum.count(results, &(&1.tool_call_id == id))
    end)
  end
end
