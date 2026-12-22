defmodule Helyx.Session.ModesTest do
  # The permission and interaction modes of a session
  # (docs/features/harness-modes.md), through the fake connected provider.
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase, only: [final_text: 1, start_core: 1, stop_session: 2]

  alias Helyx.Session
  alias Helyx.Test.Connected

  setup do
    core = start_core([Connected, Helyx.Test.Provider, Helyx.Test.Tool.Upcase])
    Process.register(self(), Connected.controller(core))
    %{core: core}
  end

  defp start_sub(core, opts) do
    {:ok, session} = Session.start(core, Keyword.put(opts, :model, "conn/echo"))
    {:ok, _, ref} = Session.subscribe(session)
    {session, ref}
  end

  defp turn_init(session, text) do
    :ok = Session.prompt(session, text)
    events = collect_until(:turn_end)
    assert_receive {:conn, :init, proc, {"echo", _tools, opts}}
    {proc, opts, events}
  end

  defp assert_closes(proc, fun) do
    mon = Process.monitor(proc)
    assert fun.() == :ok
    assert_receive {:DOWN, ^mon, :process, ^proc, _reason}
  end

  defp modes(opts), do: opts |> Keyword.take([:permission_mode, :interaction_mode]) |> Enum.sort()

  test "modes and effort flow to init and restart the provider only on change", %{core: core} do
    {session, ref} = start_sub(core, [])
    {first, opts, events} = turn_init(session, "one")
    assert final_text(events) == "echo:|one"
    assert modes(opts) == [interaction_mode: :default, permission_mode: :full_access]

    assert_closes(first, fn -> Session.set_mode(session, permission_mode: :auto) end)
    {second, opts, _} = turn_init(session, "two")
    assert second != first
    assert modes(opts) == [interaction_mode: :default, permission_mode: :auto]

    # The same modes again keep the provider.
    assert Session.set_mode(session, permission_mode: :auto) == :ok
    :ok = Session.prompt(session, "three")
    collect_until(:turn_end)
    refute_received {:conn, :init, _, _}
    Process.demonitor(ref, [:flush])
    stop_session(session, &GenServer.stop/1)

    {custom, _ref} =
      start_sub(core, permission_mode: :supervised, interaction_mode: :plan, effort: "high")

    {third, opts, _} = turn_init(custom, "one")
    assert modes(opts) == [interaction_mode: :plan, permission_mode: :supervised]
    assert opts[:effort] == "high"

    assert_closes(third, fn -> Session.set_model(custom, "conn/echo", effort: "low") end)
    {_fourth, opts, _} = turn_init(custom, "two")
    assert opts[:effort] == "low"

    # A set_model with no effort goes back to the default of the provider.
    assert Session.set_model(custom, "conn/echo") == :ok
    {_fifth, opts, _} = turn_init(custom, "three")
    assert opts[:effort] == nil
  end

  test "invalid modes, efforts, and missing sessions are rejected", %{core: core} do
    bad_starts =
      [permission_mode: "auto", interaction_mode: :spec] ++
        Enum.map(["", String.duplicate("e", 33), :high, <<0xFF>>], &{:effort, &1})

    for opt <- bad_starts do
      got = Session.start(core, [{:model, "conn/echo"}, opt])
      assert got == {:error, :invalid_mode}, "start #{inspect(opt)} => #{inspect(got)}"
    end

    {:ok, session} = Session.start(core, model: "conn/echo")
    assert Session.set_model(session, "conn/echo", effort: "") == {:error, :invalid_mode}
    assert Session.set_model(session, "conn/echo", effort: String.duplicate("e", 32)) == :ok

    for bad <- [[permission_mode: :root], [interaction_mode: "plan"], [model: "x"], [:plan]] do
      got = Session.set_mode(session, bad)
      assert got == {:error, :invalid_mode}, "set_mode #{inspect(bad)} => #{inspect(got)}"
    end

    assert Session.set_mode(%{session | id: "missing"}, interaction_mode: :plan) ==
             {:error, :session_not_found}
  end
end
