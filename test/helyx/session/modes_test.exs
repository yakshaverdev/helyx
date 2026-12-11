defmodule Helyx.Session.ModesTest do
  # The permission and interaction modes of a session
  # (docs/features/harness-modes.md), through the fake connected provider.
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase, only: [final_text: 1]

  alias Helyx.Session
  alias Helyx.Test.Connected

  setup do
    core = :"core_#{System.unique_integer([:positive])}"
    plugins = [Connected, Helyx.Test.Provider, Helyx.Test.Tool.Upcase]
    start_supervised!({Helyx.Core, name: core, plugins: plugins})
    Process.register(self(), Connected.controller(core))
    %{core: core}
  end

  defp turn(session, text) do
    :ok = Session.prompt(session, text)
    collect_until(:turn_end)
  end

  defp modes(opts), do: opts |> Keyword.take([:permission_mode, :interaction_mode]) |> Enum.sort()

  test "init gets the modes, full access and default by default", %{core: core} do
    {:ok, session} = Session.start(core, model: "conn/echo")
    {:ok, _, _} = Session.subscribe(session)

    assert final_text(turn(session, "one")) == "echo:|one"
    assert_receive {:conn, :init, _proc, {"echo", _tools, opts}}
    assert modes(opts) == [interaction_mode: :default, permission_mode: :full_access]
  end

  test "a start with other modes gives them to init; an unknown mode fails", %{core: core} do
    {:ok, session} =
      Session.start(core,
        model: "conn/echo",
        permission_mode: :supervised,
        interaction_mode: :plan
      )

    {:ok, _, _} = Session.subscribe(session)
    turn(session, "one")
    assert_receive {:conn, :init, _proc, {"echo", _tools, opts}}
    assert modes(opts) == [interaction_mode: :plan, permission_mode: :supervised]

    assert Session.start(core, model: "conn/echo", permission_mode: "auto") ==
             {:error, :invalid_mode}

    assert Session.start(core, model: "conn/echo", interaction_mode: :spec) ==
             {:error, :invalid_mode}
  end

  test "set_mode closes the idle provider, and the next turn starts one with the new modes",
       %{core: core} do
    {:ok, session} = Session.start(core, model: "conn/echo")
    {:ok, _, _} = Session.subscribe(session)
    turn(session, "one")
    assert_receive {:conn, :init, first, _}

    ref = Process.monitor(first)
    assert Session.set_mode(session, permission_mode: :auto) == :ok
    assert_receive {:DOWN, ^ref, :process, ^first, _reason}

    turn(session, "two")
    assert_receive {:conn, :init, second, {"echo", _tools, opts}}
    assert second != first
    assert modes(opts) == [interaction_mode: :default, permission_mode: :auto]

    # The same modes again keep the provider.
    assert Session.set_mode(session, permission_mode: :auto) == :ok
    turn(session, "three")
    refute_received {:conn, :init, _, _}
  end

  test "the effort of a start and of set_model goes to init; a change starts a new provider",
       %{core: core} do
    {:ok, session} = Session.start(core, model: "conn/echo", effort: "high")
    {:ok, _, _} = Session.subscribe(session)
    turn(session, "one")
    assert_receive {:conn, :init, first, {"echo", _tools, opts}}
    assert opts[:effort] == "high"

    ref = Process.monitor(first)
    assert Session.set_model(session, "conn/echo", effort: "low") == :ok
    assert_receive {:DOWN, ^ref, :process, ^first, _reason}
    turn(session, "two")
    assert_receive {:conn, :init, _second, {"echo", _tools, opts}}
    assert opts[:effort] == "low"

    # A set_model with no effort goes back to the default of the provider.
    assert Session.set_model(session, "conn/echo") == :ok
    turn(session, "three")
    assert_receive {:conn, :init, _third, {"echo", _tools, opts}}
    assert opts[:effort] == nil
  end

  test "a bad effort fails the start and the set_model", %{core: core} do
    for bad <- ["", String.duplicate("e", 33), :high, <<0xFF>>] do
      assert Session.start(core, model: "conn/echo", effort: bad) == {:error, :invalid_mode}
    end

    {:ok, session} = Session.start(core, model: "conn/echo")
    assert Session.set_model(session, "conn/echo", effort: "") == {:error, :invalid_mode}
    assert Session.set_model(session, "conn/echo", effort: String.duplicate("e", 32)) == :ok
  end

  test "set_mode checks its options", %{core: core} do
    {:ok, session} = Session.start(core, model: "conn/echo")

    for bad <- [[permission_mode: :root], [interaction_mode: "plan"], [model: "x"], [:plan]] do
      assert Session.set_mode(session, bad) == {:error, :invalid_mode}
    end

    gone = %{session | id: "missing"}
    assert Session.set_mode(gone, interaction_mode: :plan) == {:error, :session_not_found}
  end
end
