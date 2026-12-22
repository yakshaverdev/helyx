defmodule Helyx.Session.TurnRecordTest do
  # The system prompt entry of the session file (docs/features/turn-record.md).
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase, only: [final_text: 1, start_core: 2, stop_session: 2]

  alias Helyx.{Core, Session, Store}
  alias Helyx.Test.{Connected, PrepareContext, PromptContext, Provider}

  @moduletag :tmp_dir
  @cap Store.max_system_bytes()

  setup %{tmp_dir: dir} do
    %{core: start_core([Provider, PromptContext], sessions_dir: dir)}
  end

  defp start(core, opts) do
    {:ok, session} = Session.start(core, Keyword.put_new(opts, :model, "test/system"))
    {:ok, _, ref} = Session.subscribe(session)
    {session, ref}
  end

  defp stop(session, ref) do
    Process.demonitor(ref, [:flush])
    stop_session(session, &GenServer.stop/1)
  end

  defp turn(session, text) do
    :ok = Session.prompt(session, text)
    collect_until(:turn_end)
  end

  defp entries(session), do: Helyx.Test.SessionFile.entries(session.core, session.id)
  defp prompts(entries), do: for(%{"type" => "system_prompt"} = e <- entries, do: e)

  defp prompt_reply_pairs(entries) do
    entries
    |> Enum.reduce({nil, []}, fn
      %{"type" => "system_prompt", "system" => s}, {_, acc} -> {s, acc}
      %{"role" => "assistant", "content" => [%{"text" => t}]}, {s, acc} -> {s, [{s, t} | acc]}
      _, state -> state
    end)
    |> elem(1)
  end

  test "records system_prompt on change; resume skips prior", %{core: core, tmp_dir: dir} do
    {session, ref} = start(core, sessions_dir: dir)

    for text <- ["one", "two", "prompt:edited", "prompt:edited", "nil", "nil", "three"],
        do: turn(session, text)

    entries = entries(session)

    assert for(%{"system" => s, "bytes" => b} <- prompts(entries), do: {s, b}) ==
             [{"same", 4}, {"edited", 6}, {nil, 0}, {"same", 4}]

    # The prompt of each reply is the last entry before it, and it is the
    # prompt that the model answered with.
    pairs = prompt_reply_pairs(entries)
    assert length(pairs) == 7
    for {system, text} <- pairs, do: assert(text == (system || "no system"))
    stop(session, ref)

    # Entries that the writer never makes: over the cap, and non-string text field.
    store = Core.store(core)

    for attrs <- [
          %{"id" => "a", "system" => String.duplicate("y", @cap + 1), "bytes" => 1},
          %{"id" => "b", "system" => 7}
        ] do
      entry = Map.put(attrs, "type", "system_prompt")
      :ok = Store.append_entry(store, session.id, "system_prompt", entry)
    end

    {:ok, resumed, _} = Session.resume(core, sessions_dir: dir)
    {:ok, _, _} = Session.subscribe(resumed)
    assert final_text(turn(resumed, "two")) == "same"

    assert [%{"id" => "a"}, %{"id" => "b"}, %{"system" => "same"}] =
             Enum.take(prompts(entries(resumed)), -3)
  end

  test "truncates at UTF-8 cap and tracks changes past cut", %{core: core, tmp_dir: dir} do
    for {n, stored} <- [{@cap - 1, @cap - 1}, {@cap, @cap}, {@cap + 1, @cap - 1}] do
      {session, ref} = start(core, sessions_dir: dir)
      turn(session, "bytes:#{n}")
      assert [%{"system" => system, "bytes" => ^n}] = prompts(entries(session))
      assert byte_size(system) == stored, "bytes=#{n}, got #{byte_size(system)}"
      assert String.valid?(system), "bytes=#{n}"
      assert String.starts_with?(String.duplicate("x", n - 2) <> "é", system), "bytes=#{n}"
      stop(session, ref)
    end

    {session, _ref} = start(core, sessions_dir: dir)

    for text <- ["bytes:#{@cap + 10}", "bytes:#{@cap + 20}", "bytes:#{@cap + 20}"],
        do: turn(session, text)

    assert Enum.map(prompts(entries(session)), & &1["bytes"]) == [@cap + 10, @cap + 20]
  end

  test "handles non-UTF-8, no-file, and store write failure", %{core: core, tmp_dir: dir} do
    {session, ref} = start(core, sessions_dir: dir)
    expected_err = inspect({:bad_context, :model_context})
    assert %{outcome: :error, error: ^expected_err} = List.last(turn(session, "raw")).data
    assert prompts(entries(session)) == []
    assert final_text(turn(session, "one")) == "same"
    stop(session, ref)

    {mem, mem_ref} = start(core, [])
    assert final_text(turn(mem, "prompt:x")) == "x"
    assert :sys.get_state(Session.pid(mem)).save == :never
    stop(mem, mem_ref)

    # The user message is written; the build sets the store read-only before the
    # system_prompt entry, so this runs last on the shared Core.
    {broken, _ref} = start(core, sessions_dir: dir)
    broken_events = turn(broken, "break")
    assert final_text(broken_events) == "same"
    assert [_notice] = of_type(broken_events, :notice)
    assert [%{"role" => "user"}] = entries(broken)
    assert {:stopped, _} = :sys.get_state(Session.pid(broken)).save
  end

  test "the answer to a context request writes the prompt that it sends", %{tmp_dir: dir} do
    d = Path.join(dir, "context")
    core = start_core([Connected, PrepareContext], sessions_dir: d)
    Process.register(self(), Connected.controller(core))
    {session, _ref} = start(core, model: "conn/context", sessions_dir: d)
    :ok = Session.prompt(session, "one")
    assert_receive {:conn, :turn, proc, {:turn, turn_id, _}}
    send(proc, {:need_context, turn_id, "fresh"})
    assert_receive {:conn, :context, ^proc, {:context, ^turn_id, {:ok, _}}}
    collect_until(:turn_end)
    expected = "prepared for #{turn_id}"
    assert [%{"system" => "prepared"}, %{"system" => ^expected}] = prompts(entries(session))
  end
end
