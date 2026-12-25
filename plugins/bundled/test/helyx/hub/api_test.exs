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

    {:ok, unrecorded} = Helyx.Sessions.start(ctx.core, model: "fake/echo", cwd: ctx.dir)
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
    assert {:ok, bob_parent} = start(ctx, ctx.bob)
    :ok = Helyx.Sessions.stop(bob_parent)

    # Non-default user can start a child session via `:parent` with derived child ID, and
    # explicit `parent: nil` still uses the reserved ID.
    parent_link = %{session_id: bob_parent.id, call_id: "call_1"}
    expected_child_id = Helyx.Sessions.child_id(bob_parent.id, "call_1")

    assert {:ok, %Helyx.Session{id: ^expected_child_id} = child} =
             Hub.start_session(ctx.hub, ctx.ann,
               cwd: ctx.dir,
               model: "fake/echo",
               parent: parent_link
             )

    assert Hub.owner(ctx.hub, expected_child_id) == {:ok, ctx.ann}
    :ok = Helyx.Sessions.stop(child)

    # Explicit `parent: nil` uses the Hub-reserved ID so default owner's feed never sees it.
    assert {:ok, _} =
             Hub.call(ctx.hub, {:records_subscribe, %{user: ctx.owner, token: nil}, self()})

    assert {:ok, nil_parent} =
             Hub.start_session(ctx.hub, ctx.ann,
               cwd: ctx.dir,
               model: "fake/echo",
               parent: nil
             )

    assert Hub.owner(ctx.hub, nil_parent.id) == {:ok, ctx.ann}
    refute_receive {:record_change, _}, 50
    :ok = Helyx.Sessions.stop(nil_parent)

    # Concurrent duplicate child reservation returns :eexist for every user (including default
    # owner) and keeps the first caller's reservation intact until released.
    dup_link = %{session_id: bob_parent.id, call_id: "call_2"}
    dup_id = Helyx.Sessions.child_id(bob_parent.id, "call_2")

    assert {:ok, ^dup_id} =
             Hub.call(ctx.hub, {:start, %{user: ctx.ann, token: nil}, byte_size(ctx.dir), dup_id})

    for user <- [ctx.bob, ctx.owner] do
      assert Task.await(
               Task.async(fn ->
                 Hub.start_session(ctx.hub, user,
                   cwd: ctx.dir,
                   model: "fake/echo",
                   parent: dup_link
                 )
               end)
             ) == {:error, :eexist}
    end

    # Reservation is still held after failed duplicates; releasing lets owner start it, then
    # starting an already-existing child ID returns :eexist.
    assert Task.await(
             Task.async(fn ->
               Hub.start_session(ctx.hub, ctx.owner,
                 cwd: ctx.dir,
                 model: "fake/echo",
                 parent: dup_link
               )
             end)
           ) == {:error, :eexist}

    assert :ok = Hub.call(ctx.hub, :release)

    assert {:ok, %Helyx.Session{id: ^dup_id} = owned_child} =
             Hub.start_session(ctx.hub, ctx.owner,
               cwd: ctx.dir,
               model: "fake/echo",
               parent: dup_link
             )

    assert Hub.start_session(ctx.hub, ctx.ann,
             cwd: ctx.dir,
             model: "fake/echo",
             parent: dup_link
           ) == {:error, :eexist}

    :ok = Helyx.Sessions.stop(owned_child)
  end

  test "stopped Hub returns :timeout across API calls", ctx do
    :ok = stop_supervised(:hub)
    assert Hub.owner(ctx.hub, @missing) == {:error, :timeout}
    assert Hub.start_session(ctx.hub, ctx.ann, cwd: ctx.dir) == {:error, :timeout}

    assert Hub.authorize(ctx.hub, ctx.ann, "history", %{"session" => @missing}) ==
             {:error, :timeout}
  end
end
