defmodule Helyx.Session.ModelContextTest do
  # The start option `:model_context`: a session picks one of the
  # ModelContext plugins of its Core, the first by default, and a resume
  # gets the first (docs/features/session-model-context.md).
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1]
  import Helyx.Test.SessionCase, only: [final_text: 1, start_core: 2]

  alias Helyx.{Core, Session, Sessions}
  alias Helyx.Test.{Compaction, ModelContext, PrepareContext, Provider}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    plugins = [Provider, ModelContext, PrepareContext]
    %{core: start_core(plugins, sessions_dir: dir, model: "test/system")}
  end

  defp start(core, dir, opts),
    do: Session.start(core, [model: "test/system", cwd: dir, sessions_dir: dir] ++ opts)

  defp system(session) do
    {:ok, _snapshot, ref} = Session.subscribe(session)
    :ok = Session.prompt(session, "system")
    text = final_text(collect_until(:turn_end))
    Process.demonitor(ref, [:flush])
    text
  end

  test "selects ModelContext, forwards, and resets on resume", %{core: core, tmp_dir: dir} do
    assert Core.plugins(core, Helyx.ModelContext) == [ModelContext, PrepareContext]

    for {opts, expected} <- [
          {[], "built for #{dir}"},
          {[model_context: nil], "built for #{dir}"},
          {[model_context: PrepareContext], "prepared"},
          {[model_context: ModelContext], "built for #{dir}"}
        ] do
      {:ok, session} = start(core, dir, opts)
      got = system(session)
      assert got == expected, "opts=#{inspect(opts)}, got: #{inspect(got)}"
    end

    {:ok, via_sessions} = Sessions.start(core, cwd: dir, model_context: PrepareContext)
    assert system(via_sessions) == "prepared"
    :ok = Sessions.stop(via_sessions)

    {:ok, resumed, _} = Session.resume(core, sessions_dir: dir, id: via_sessions.id)
    assert system(resumed) == "built for #{dir}"

    assert Sessions.start(core, cwd: dir, model_context: Compaction) ==
             {:error, :invalid_model_context}
  end

  test "rejects unregistered values and bare Core takes only nil", %{core: core, tmp_dir: dir} do
    # A registered plugin of another interface, a ModelContext that this
    # Core did not register, an Erlang module, the name as a string, and
    # other terms.
    for bad <- [
          Provider,
          Compaction,
          Helyx.ModelContext,
          :lists,
          "Elixir.Helyx.Test.ModelContext",
          [ModelContext],
          1
        ] do
      got = start(core, dir, model_context: bad)
      assert got == {:error, :invalid_model_context}, "bad=#{inspect(bad)}, got: #{inspect(got)}"
    end

    assert {:ok, []} = Helyx.DB.all(Core.store(core), "SELECT id FROM sessions")
    assert Sessions.list_live(core) == []

    d = Path.join(dir, "bare")
    bare = start_core([Provider], sessions_dir: d)
    {:ok, session} = start(bare, d, model_context: nil)
    assert system(session) == "no system"
    assert start(bare, d, model_context: ModelContext) == {:error, :invalid_model_context}
  end
end
