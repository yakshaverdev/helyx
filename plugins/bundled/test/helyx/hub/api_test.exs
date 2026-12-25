defmodule Helyx.Hub.ApiTest do
  use ExUnit.Case, async: true

  alias Helyx.Hub
  alias Helyx.Provider.Fake
  alias Helyx.Session

  @moduletag :tmp_dir
  @missing "AAAAAAAAAAAA"

  setup %{tmp_dir: dir} do
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake], sessions_dir: data}, id: :core)
    hub = start_supervised!({Hub, core: core}, id: :hub)
    %{hub: hub, core: core, dir: dir}
  end

  test "start_session validates cwd, links thread_of, and exists?/resume track sessions", ctx do
    assert Hub.start_session(ctx.hub, cwd: 123, model: "fake/echo") == {:error, :invalid_cwd}
    assert {:error, {:invalid_model_ref, _}} = Hub.start_session(ctx.hub, model: "bad")

    {:ok, %Session{id: parent_id} = parent} =
      Hub.start_session(ctx.hub, cwd: ctx.dir, model: "fake/echo")

    assert Hub.exists?(ctx.hub, parent_id) == {:ok, true}
    assert Hub.exists?(ctx.hub, @missing) == {:ok, false}

    {:ok, %Session{id: thread_id} = thread} =
      Hub.start_session(ctx.hub, cwd: ctx.dir, model: "fake/echo", thread_of: parent_id)

    assert {:ok, %{parent: {^parent_id, "thread"}}} =
             Helyx.Hub.Records.get(Hub.config!(ctx.hub), thread_id)

    :ok = Helyx.Sessions.stop(parent)
    :ok = Helyx.Sessions.stop(thread)

    assert {:ok, resumed} = Hub.resume(ctx.hub, parent_id)
    assert resumed.id == parent_id
    assert Hub.resume(ctx.hub, @missing) == {:error, :session_not_found}
    :ok = Helyx.Sessions.stop(resumed)
  end

  test "stopped Hub returns :timeout across API calls", ctx do
    :ok = stop_supervised(:hub)
    assert Hub.exists?(ctx.hub, @missing) == {:error, :timeout}
    assert Hub.start_session(ctx.hub, cwd: ctx.dir) == {:error, :timeout}
  end
end
