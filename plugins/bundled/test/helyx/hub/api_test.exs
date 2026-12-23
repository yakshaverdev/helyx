defmodule Helyx.Hub.ApiTest do
  use ExUnit.Case, async: true

  alias Helyx.Hub
  alias Helyx.Provider.Fake
  alias Helyx.Session

  @moduletag :tmp_dir
  @missing "AAAAAAAAAAAA"

  setup %{tmp_dir: dir} = ctx do
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake], sessions_dir: data}, id: :core)
    opts = [core: core, default_owner: "owner", max_live_sessions: ctx[:max_live] || 64]
    hub = start_supervised!({Hub, opts}, id: :hub)
    {:ok, [%{id: owner}]} = Hub.users(hub)
    {:ok, %{id: ann}} = Hub.add_user(hub, "ann")
    {:ok, %{id: bob}} = Hub.add_user(hub, "bob")
    %{hub: hub, core: core, owner: owner, ann: ann, bob: bob, dir: dir}
  end

  defp start(ctx, user, opts \\ []),
    do: Hub.start_session(ctx.hub, user, Keyword.merge([cwd: ctx.dir, model: "fake/echo"], opts))

  test "owner and authorize enforce user isolation and default-owner fallback", ctx do
    {:ok, %Session{id: id} = session} = start(ctx, ctx.ann)
    assert is_pid(Session.pid(session))
    assert Hub.owner(ctx.hub, id) == {:ok, ctx.ann}

    {:ok, unrecorded} = Session.start(ctx.core, model: "fake/echo", cwd: ctx.dir)
    assert Hub.owner(ctx.hub, unrecorded.id) == {:ok, ctx.owner}
    assert Hub.owner(ctx.hub, @missing) == {:error, :session_not_found}

    for {op, extra} <- [{"history", %{}}, {"subscribe", %{}}, {"prompt", %{"text" => "hi"}}] do
      assert Hub.authorize(ctx.hub, ctx.ann, op, Map.put(extra, "session", id)) == :ok,
             "owner #{op}"
    end

    for sid <- [id, @missing],
        {op, extra} <- [{"history", %{}}, {"steer", %{"text" => "hi"}}, {"stop", %{}}] do
      assert Hub.authorize(ctx.hub, ctx.bob, op, Map.put(extra, "session", sid)) ==
               {:error, :session_not_found},
             "bob #{op} #{sid}"
    end
  end

  @tag max_live: 1
  test "start_session validates inputs, enforces cap, and releases failed starts", ctx do
    assert Hub.start_session(ctx.hub, ctx.ann, cwd: 123, model: "fake/echo") ==
             {:error, :invalid_cwd}

    {:ok, %{id: gone}} = Hub.add_user(ctx.hub, "gone")
    :ok = Hub.remove_user(ctx.hub, gone)
    assert start(ctx, gone) == {:error, :unknown_user}
    assert Helyx.Sessions.list_live(ctx.core) == []

    assert {:error, {:invalid_model_ref, _}} = start(ctx, ctx.ann, model: "bad")
    assert {:ok, s_nil} = Hub.start_session(ctx.hub, ctx.ann, model: "fake/echo")

    assert Hub.start_session(ctx.hub, ctx.ann, cwd: ctx.dir, model: "fake/echo") ==
             {:error, :too_many_sessions}

    :ok = Helyx.Sessions.stop(s_nil)
    assert {:ok, _} = start(ctx, ctx.bob)
  end

  test "stopped Hub returns :timeout across API calls", ctx do
    :ok = stop_supervised(:hub)
    assert Hub.owner(ctx.hub, @missing) == {:error, :timeout}
    assert Hub.start_session(ctx.hub, ctx.ann, cwd: ctx.dir) == {:error, :timeout}

    assert Hub.authorize(ctx.hub, ctx.ann, "history", %{"session" => @missing}) ==
             {:error, :timeout}
  end
end
