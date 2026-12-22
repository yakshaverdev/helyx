defmodule Helyx.Session.UserTextTest do
  # The optional ModelContext callback `user_text/2`: the session asks the
  # plugin for the text of a user message before the text checks
  # (docs/features/skills.md, docs/features/session-model-context.md).
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1]
  import Helyx.Test.SessionCase, only: [start_core: 1, user_texts: 1]

  alias Helyx.{Session, Sessions}
  alias Helyx.Test.{ModelContext, Provider, UserText}

  @moduletag :tmp_dir
  @ops [:prompt, :steer, :follow_up]

  setup do
    %{core: start_core([Provider, UserText])}
  end

  defp run_op(core, op, text, start_opts, send_opts) do
    {:ok, session} = Session.start(core, [model: "test/ok"] ++ start_opts)
    {:ok, _snapshot, ref} = Session.subscribe(session)
    :ok = apply(Session, op, [session, text, send_opts])
    texts = user_texts(collect_until(:turn_end))
    Process.demonitor(ref, [:flush])
    :ok = Sessions.stop(session)
    texts
  end

  test "expands user-origin text with cwd across all ops, leaving product origin unchanged",
       %{core: core, tmp_dir: dir} do
    cases = [{[], "expanded"}, {[origin: %{kind: :product, id: "p1"}], "expand me"}]

    for op <- @ops, {send_opts, expected} <- cases do
      got = run_op(core, op, "expand me", [], send_opts)
      assert got == [expected], "#{op} #{inspect(send_opts)} => #{inspect(got)}"
    end

    assert run_op(core, :prompt, "cwd", [cwd: dir], []) == ["cwd:" <> dir]
  end

  test "a plugin with no user_text/2 changes nothing", %{tmp_dir: dir} do
    for plugins <- [[Provider, ModelContext], [Provider]] do
      got = run_op(start_core(plugins), :prompt, "expand me", [cwd: dir], [])
      assert got == ["expand me"], "#{inspect(plugins)} => #{inspect(got)}"
    end
  end

  test "rejects oversized expanded text and stopped sessions across all ops", %{core: core} do
    {:ok, session} = Session.start(core, model: "test/ok")
    {:ok, _snapshot, ref} = Session.subscribe(session)

    for op <- @ops do
      got = apply(Session, op, [session, "too large"])
      assert got == {:error, :text_too_large}, "#{op} => #{inspect(got)}"
    end

    refute_received {:helyx_event, _}
    Process.demonitor(ref, [:flush])
    :ok = Sessions.stop(session)

    for op <- @ops do
      got = apply(Session, op, [session, "expand me"])
      assert got == {:error, :session_not_found}, "#{op} => #{inspect(got)}"
    end
  end
end
