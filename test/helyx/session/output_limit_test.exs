defmodule Helyx.Session.OutputLimitTest do
  # The start option `:max_output_tokens`: checked at start, kept across turns,
  # unaffected by `provider_opts`, cleared on resume, and refused for providers
  # that cannot apply it at start or model switch (docs/features/output-limit.md).
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1]
  import Helyx.Test.SessionCase, only: [final_text: 1, start_core: 2]

  alias Helyx.{Core, Session, Sessions, Store}
  alias Helyx.Test.{BadLimit, Connected, Provider, ProviderOther}

  @moduletag :tmp_dir
  @max 2_147_483_647

  setup %{tmp_dir: dir} do
    opts = [sessions_dir: dir, model: "test/limit"]
    %{core: start_core([Provider, ProviderOther, Connected], opts)}
  end

  defp start(core, dir, model, opts),
    do: Session.start(core, [model: model, cwd: dir, sessions_dir: dir] ++ opts)

  defp text(session) do
    :ok = Session.prompt(session, "go")
    final_text(collect_until(:turn_end))
  end

  defp start_sub(core, dir, model, opts) do
    {:ok, session} = start(core, dir, model, opts)
    {:ok, _snapshot, ref} = Session.subscribe(session)
    {session, ref}
  end

  defp stop_sub(session, ref) do
    Process.demonitor(ref, [:flush])
    :ok = Sessions.stop(session)
  end

  test "enforces max_output_tokens and clears on resume", %{core: core, tmp_dir: dir} do
    assert Core.limit_providers(core) == [Provider]
    bad_core = :"core_#{System.unique_integer([:positive])}"

    assert Core.start_link(name: bad_core, plugins: [Provider, BadLimit]) ==
             {:error, {:invalid_max_output_tokens, BadLimit}}

    for {opts, seen} <- [
          {[], "nil"},
          {[max_output_tokens: nil], "nil"},
          {[max_output_tokens: 1], "1"},
          {[max_output_tokens: @max], "#{@max}"},
          {[max_output_tokens: 7, provider_opts: [max_output_tokens: 99]], "7"},
          {[provider_opts: [max_output_tokens: 99]], "nil"}
        ] do
      {session, ref} = start_sub(core, dir, "test/limit", opts)
      assert {text(session), text(session)} == {seen, seen}, inspect(opts)
      stop_sub(session, ref)
    end

    # Sessions.start/2 passes max_output_tokens through.
    {:ok, via_sessions} = Sessions.start(core, cwd: dir, max_output_tokens: 3)
    {:ok, _, via_ref} = Session.subscribe(via_sessions)
    assert text(via_sessions) == "3"
    stop_sub(via_sessions, via_ref)

    # Resume preserves the saved limit and narrows monotonically.
    {session, ref} = start_sub(core, dir, "test/limit", max_output_tokens: 7)
    assert {text(session), text(session)} == {"7", "7"}
    stop_sub(session, ref)
    {:ok, resumed, _} = Session.resume(core, sessions_dir: dir, cwd: dir, id: session.id)
    {:ok, _, r1} = Session.subscribe(resumed)
    assert text(resumed) == "7"
    stop_sub(resumed, r1)

    {:ok, broader, _} =
      Session.resume(core, sessions_dir: dir, cwd: dir, id: session.id, max_output_tokens: 99)

    {:ok, _, r2} = Session.subscribe(broader)
    assert text(broader) == "7"
    stop_sub(broader, r2)

    {:ok, narrower, _} =
      Session.resume(core, sessions_dir: dir, cwd: dir, id: session.id, max_output_tokens: 5)

    {:ok, _, _} = Session.subscribe(narrower)
    assert text(narrower) == "5"
  end

  test "rejects bad limits and unsupported providers", %{core: core, tmp_dir: dir} do
    for bad <- [0, -1, @max + 1, 1.0, 7.5, "7", :seven, [7], {7}, %{}, true] do
      got = start(core, dir, "test/limit", max_output_tokens: bad)
      assert got == {:error, :invalid_max_output_tokens}, "bad=#{inspect(bad)} => #{inspect(got)}"
    end

    for {model, id} <- [{"other/x", "other"}, {"conn/echo", "conn"}] do
      got = start(core, dir, model, max_output_tokens: 7)
      assert got == {:error, {:max_output_tokens_unsupported, id}}, "#{model} => #{inspect(got)}"
    end

    assert Sessions.start(core, cwd: dir, max_output_tokens: 0) ==
             {:error, :invalid_max_output_tokens}

    assert Sessions.start(core, cwd: dir, model: "other/x", max_output_tokens: 3) ==
             {:error, {:max_output_tokens_unsupported, "other"}}

    assert {:ok, []} = Store.list_sessions(Core.store(core))

    # Without the limit, unsupported providers start normally.
    for model <- ["other/x", "conn/echo"] do
      got = start(core, dir, model, [])
      assert match?({:ok, _}, got), "#{model} => #{inspect(got)}"
    end

    # Unsupported model switch keeps model and limit; same-provider switch keeps limit.
    {session, _ref} = start_sub(core, dir, "test/limit", max_output_tokens: 7)

    assert Session.set_model(session, "other/x") ==
             {:error, {:max_output_tokens_unsupported, "other"}}

    assert text(session) == "7"
    assert Session.set_model(session, "test/limit") == :ok
    assert text(session) == "7"

    # A session with no limit switches to any provider.
    {free, _ref} = start_sub(core, dir, "test/limit", [])
    assert Session.set_model(free, "other/x") == :ok
    assert text(free) == "from other"
  end
end
