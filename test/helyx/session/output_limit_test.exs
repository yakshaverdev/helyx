defmodule Helyx.Session.OutputLimitTest do
  # The start option `:max_output_tokens`: checked at start, kept across turns,
  # unaffected by `provider_opts`, cleared on resume, and refused for providers
  # that cannot apply it at start or model switch (docs/features/output-limit.md).
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1]
  import Helyx.Test.SessionCase, only: [start_core: 2, final_text: 1]

  alias Helyx.Session

  @moduletag :tmp_dir

  @max 2_147_483_647

  setup %{tmp_dir: dir} do
    %{
      core:
        start_core([Helyx.Test.Provider, Helyx.Test.ProviderOther, Helyx.Test.Connected],
          sessions_dir: dir
        )
    }
  end

  defp start(core, dir, model, opts),
    do: Session.start(core, [model: model, cwd: dir, sessions_dir: dir] ++ opts)

  defp text(session, prompt \\ "go") do
    :ok = Session.prompt(session, prompt)
    final_text(collect_until(:turn_end))
  end

  defp subscribed(session) do
    {:ok, _snapshot, _ref} = Session.subscribe(session)
    session
  end

  test "applies max_output_tokens across turns, ignores provider_opts override, and clears on resume",
       %{core: core, tmp_dir: dir} do
    assert Helyx.Core.limit_providers(core) == [Helyx.Test.Provider]

    for {opts, seen} <- [
          {[], "nil"},
          {[max_output_tokens: nil], "nil"},
          {[max_output_tokens: 1], "1"},
          {[max_output_tokens: 7], "7"},
          {[max_output_tokens: @max], "#{@max}"},
          {[max_output_tokens: 7, provider_opts: [max_output_tokens: 99]], "7"},
          {[provider_opts: [max_output_tokens: 99]], "nil"}
        ] do
      {:ok, session} = start(core, dir, "test/limit", opts)
      session = subscribed(session)
      assert text(session) == seen
      assert text(session) == seen
    end

    # Resume runs with no limit.
    {:ok, session} = start(core, dir, "test/limit", max_output_tokens: 7)
    assert text(subscribed(session)) == "7"
    :ok = Helyx.Sessions.stop(session)

    {:ok, resumed, _} = Session.resume(core, sessions_dir: dir, cwd: dir, id: session.id)
    assert text(subscribed(resumed)) == "nil"
  end

  test "rejects bad values and unsupported providers on start and model switch without saving",
       %{core: core, tmp_dir: dir} do
    for bad <- [0, -1, @max + 1, 1.0, 7.5, "7", :seven, [7], {7}, %{}, true] do
      assert start(core, dir, "test/limit", max_output_tokens: bad) ==
               {:error, :invalid_max_output_tokens},
             inspect(bad)
    end

    assert start(core, dir, "other/x", max_output_tokens: 7) ==
             {:error, {:max_output_tokens_unsupported, "other"}}

    assert start(core, dir, "conn/echo", max_output_tokens: 7) ==
             {:error, {:max_output_tokens_unsupported, "conn"}}

    assert {:ok, []} = Helyx.Store.list_sessions(Helyx.Core.store(core))

    # Without the limit, unsupported providers start normally.
    assert {:ok, _} = start(core, dir, "other/x", [])
    assert {:ok, _} = start(core, dir, "conn/echo", [])

    # Model switch to unsupported provider keeps model and limit; same-provider switch keeps limit.
    {:ok, session} = start(core, dir, "test/limit", max_output_tokens: 7)
    session = subscribed(session)

    assert Session.set_model(session, "other/x") ==
             {:error, {:max_output_tokens_unsupported, "other"}}

    assert text(session) == "7"
    assert Session.set_model(session, "test/limit") == :ok
    assert text(session) == "7"

    # A session with no limit switches to any provider.
    {:ok, free} = start(core, dir, "test/limit", [])
    free = subscribed(free)
    assert Session.set_model(free, "other/x") == :ok
    assert text(free) == "from other"
  end

  test "Helyx.Sessions.start/2 passes max_output_tokens and Core rejects non-boolean max_output_tokens?/0",
       %{tmp_dir: dir} do
    bad_core = :"core_#{System.unique_integer([:positive])}"

    assert Helyx.Core.start_link(
             name: bad_core,
             plugins: [Helyx.Test.Provider, Helyx.Test.BadLimit]
           ) == {:error, {:invalid_max_output_tokens, Helyx.Test.BadLimit}}

    core = :"core_#{System.unique_integer([:positive])}"
    d = Path.join(dir, "sessions")

    start_supervised!(
      {Helyx.Core,
       name: core,
       sessions_dir: d,
       model: "test/limit",
       plugins: [Helyx.Test.Provider, Helyx.Test.ProviderOther]},
      id: core
    )

    {:ok, session} = Helyx.Sessions.start(core, cwd: dir, max_output_tokens: 3)
    assert text(subscribed(session)) == "3"

    assert Helyx.Sessions.start(core, cwd: dir, max_output_tokens: 0) ==
             {:error, :invalid_max_output_tokens}

    assert Helyx.Sessions.start(core, cwd: dir, model: "other/x", max_output_tokens: 3) ==
             {:error, {:max_output_tokens_unsupported, "other"}}
  end
end
