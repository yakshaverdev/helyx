defmodule Helyx.AsideTest do
  use ExUnit.Case, async: true

  alias Helyx.{Aside, Message, Store}
  alias Helyx.Session.Id

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    core = :"core_#{System.unique_integer([:positive])}"
    plugins = [Helyx.Provider.Fake, Helyx.Provider.Codex]
    start_supervised!({Helyx.Core, name: core, plugins: plugins, sessions_dir: dir})

    id = Id.new()
    {:ok, handle} = Store.create_session(Helyx.Core.store(core), id, dir, "fake/echo")
    user = %{Message.user("fix the flaky test") | id: Id.new(), origin: %{kind: :user, id: nil}}
    {:ok, _handle} = Store.append_message(handle, user)

    %{core: core, id: id}
  end

  test "answers from the transcript and the question, with the model of the session", %{
    core: core,
    id: id
  } do
    assert {:ok, answer} = Aside.ask(core, id, "which test?", [])
    assert answer =~ "fix the flaky test"
    assert answer =~ "which test?"
  end

  test "leaves the transcript as it was", %{core: core, id: id} do
    {:ok, before} = Store.list_entries(Helyx.Core.store(core), session_id: id)
    :ok = Helyx.Provider.Fake.script(core, "aside", [["the auth test"]])
    assert Aside.ask(core, id, "which test?", model: "fake/aside") == {:ok, "the auth test"}
    assert Store.list_entries(Helyx.Core.store(core), session_id: id) == {:ok, before}
  end

  test "an unknown session, a large question, and a harness model give an error", %{
    core: core,
    id: id
  } do
    assert Aside.ask(core, Id.new(), "why?", []) == {:error, :not_found}
    assert Aside.ask(core, "../bad", "why?", []) == {:error, :not_found}
    assert Aside.ask(core, id, String.duplicate("a", 65_537), []) == {:error, :text_too_large}

    assert Aside.ask(core, id, "why?", model: "codex/gpt-5") ==
             {:error, {:unsupported_provider, "codex"}}
  end
end
