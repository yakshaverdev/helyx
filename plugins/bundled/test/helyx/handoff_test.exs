defmodule Helyx.HandoffTest do
  use ExUnit.Case, async: true

  alias Helyx.{Handoff, Message, Store}
  alias Helyx.Session.Id

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Helyx.Provider.Fake], sessions_dir: dir})

    id = Id.new()
    {:ok, handle} = Store.create_session(Helyx.Core.store(core), id, dir, "fake/echo")
    user = %{Message.user("port the parser") | id: Id.new(), origin: %{kind: :user, id: nil}}
    {:ok, _handle} = Store.append_message(handle, user)

    %{core: core, id: id}
  end

  test "drafts a prompt from the transcript and the goal", %{core: core, id: id} do
    assert {:ok, prompt} = Handoff.draft(core, id, goal: "only the tests")
    assert prompt =~ "port the parser"
    assert prompt =~ "only the tests"
  end

  test "asks the model for a handoff, trimmed, with no goal", %{core: core, id: id} do
    assert {:ok, system} = Handoff.draft(core, id, model: "fake/system")
    assert system =~ "handoff"

    :ok = Helyx.Provider.Fake.script(core, "handoff", [["  Continue the port.\n"]])
    assert Handoff.draft(core, id, model: "fake/handoff") == {:ok, "Continue the port."}
  end

  test "an unknown session and a large goal give an error", %{core: core, id: id} do
    assert Handoff.draft(core, Id.new(), []) == {:error, :not_found}

    assert Handoff.draft(core, id, goal: String.duplicate("a", 65_537)) ==
             {:error, :text_too_large}
  end
end
