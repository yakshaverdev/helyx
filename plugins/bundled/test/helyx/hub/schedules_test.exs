defmodule Helyx.Hub.SchedulesTest do
  use ExUnit.Case, async: true

  import Helyx.Test.HubWake, only: [now: 0, serve: 1, start: 1, user: 2]

  alias Helyx.Hub
  alias Helyx.Test.WireClient, as: Client

  @moduletag :tmp_dir

  @missing "AAAAAAAAAAAA"
  @max_prompt 16_384
  @max_ahead 31_622_400

  setup context, do: serve(context)

  defp req(socket, op, params), do: Client.request(socket, "r", op, params)

  defp create(socket, session, fields \\ %{}) do
    params = Map.merge(%{"session" => session, "at" => now() + 600, "prompt" => "hi"}, fields)
    req(socket, "hub.schedules.create", params)
  end

  defp status(%{"ok" => true}), do: :ok
  defp status(%{"error" => %{"code" => code}}), do: code

  test "create, list, delete, and per-session cap of 16 schedules", context do
    {_ann, ann} = user(context, "ann")
    session = start(ann)
    at = now() + 600

    assert %{"result" => %{"schedule" => schedule}} =
             create(ann, session, %{"at" => at, "every" => 3_600, "prompt" => "report"})

    assert %{
             "session" => ^session,
             "at" => ^at,
             "every" => 3_600,
             "prompt" => "report",
             "pending" => true,
             "last_at" => nil,
             "last_outcome" => nil,
             "timezone" => nil,
             "local_time" => nil,
             "weekdays" => nil,
             "id" => id
           } = schedule

    # The delivery id of the pending wake-up is not exposed on the wire.
    assert map_size(schedule) == 11
    assert %{"result" => %{"schedules" => [^schedule]}} = req(ann, "hub.schedules.list", %{})
    by_session = req(ann, "hub.schedules.list", %{"session" => session})
    assert %{"result" => %{"schedules" => [^schedule]}} = by_session

    assert %{"result" => %{}} = req(ann, "hub.schedules.delete", %{"schedule" => id})
    assert %{"result" => %{"schedules" => []}} = req(ann, "hub.schedules.list", %{})
    assert status(req(ann, "hub.schedules.delete", %{"schedule" => id})) == "unknown_schedule"

    for _ <- 1..16, do: assert(status(create(ann, session)) == :ok)
    assert status(create(ann, session)) == "too_many_schedules"
    assert status(create(ann, start(ann))) == :ok
  end

  test "param bounds enforce at, every, prompt size, and request schemas", context do
    {_ann, ann} = user(context, "ann")
    session = start(ann)
    max_p = String.duplicate("p", @max_prompt)

    ok_fields = [
      %{"at" => now() + @max_ahead},
      %{"every" => 300},
      %{"every" => 2_678_400},
      %{"prompt" => max_p},
      %{"prompt" => String.duplicate("p", @max_prompt - 2) <> "é"}
    ]

    for f <- ok_fields, do: assert(status(create(ann, session, f)) == :ok, inspect(f))

    bad_fields =
      Enum.map([now() + @max_ahead + 5, now() - 1, "soon"], &%{"at" => &1}) ++
        Enum.map([299, 2_678_401, nil, "daily"], &%{"every" => &1}) ++
        Enum.map(["", 7], &%{"prompt" => &1}) ++ [%{"extra" => 1}]

    for f <- bad_fields, do: assert(status(create(ann, session, f)) == "bad_params", inspect(f))

    for p <- [max_p <> "p", String.duplicate("p", @max_prompt - 1) <> "é"],
        do: assert(status(create(ann, session, %{"prompt" => p})) == "text_too_large")

    assert status(req(ann, "hub.schedules.create", %{"session" => session, "prompt" => "x"})) ==
             "bad_params"

    assert status(req(ann, "hub.schedules.list", %{"session" => 1})) == "bad_params"
    assert status(req(ann, "hub.schedules.list", %{"other" => "x"})) == "bad_params"
    assert status(req(ann, "hub.schedules.delete", %{})) == "bad_params"
  end

  test "another user's private or stopped session looks missing; shared is forbidden", context do
    {_ann, ann} = user(context, "ann")
    {_bob, bob} = user(context, "bob")
    [private, shared, stopped] = [start(ann), start(ann), start(ann)]
    :ok = status(req(ann, "hub.records.update", %{"session" => shared, "visibility" => "hub"}))
    :ok = status(req(ann, "stop", %{"session" => stopped}))

    for session <- [private, stopped] do
      assert create(bob, session)["error"] == create(bob, @missing)["error"]
      assert status(create(bob, session)) == "session_not_found"

      assert req(bob, "hub.schedules.list", %{"session" => session})["error"] ==
               req(bob, "hub.schedules.list", %{"session" => @missing})["error"]
    end

    assert status(create(bob, private, %{"every" => 1})) == "bad_params"
    assert status(create(bob, @missing, %{"every" => 1})) == "bad_params"
    assert status(create(bob, shared)) == "forbidden"
    shared_list = req(bob, "hub.schedules.list", %{"session" => shared})
    assert %{"result" => %{"schedules" => []}} = shared_list

    assert status(create(ann, stopped)) == :ok
    %{"result" => %{"schedule" => %{"id" => id}}} = create(ann, private)
    assert status(req(bob, "hub.schedules.delete", %{"schedule" => id})) == "unknown_schedule"
    assert %{"result" => %{"schedules" => []}} = req(bob, "hub.schedules.list", %{})
    assert %{"result" => %{"schedules" => [_, _]}} = req(ann, "hub.schedules.list", %{})
  end

  test "Hub.schedule/3, schedules/3, and delete_schedule/3 enforce ownership and bounds",
       context do
    opts = [cwd: File.cwd!(), model: "fake/echo"]
    {:ok, unrecorded} = Helyx.Sessions.start(context.core, opts)
    {:ok, %{id: ann}} = Hub.add_user(context.hub, "ann")
    {:ok, %{id: bob}} = Hub.add_user(context.hub, "bob")
    hub = context.hub
    owner = context.owner

    # A session with no record belongs to the default owner.
    base = %{"session" => unrecorded.id, "at" => now() + 600, "prompt" => "hi"}
    uid = unrecorded.id

    assert {:ok, %{session: ^uid, pending: true, every: nil, prompt: "hi"}} =
             Hub.schedule(hub, owner, base)

    assert Hub.schedule(hub, ann, base) == {:error, :session_not_found}
    assert Hub.schedule(hub, "nobody", base) == {:error, :unknown_user}
    assert Hub.schedule(hub, owner, %{base | "at" => 0}) == {:error, :bad_params}
    assert Hub.schedule(hub, owner, %{base | "prompt" => <<0xFF>>}) == {:error, :bad_params}
    big = String.duplicate("p", @max_prompt + 1)
    assert Hub.schedule(hub, owner, %{base | "prompt" => big}) == {:error, :text_too_large}

    {:ok, one} = Hub.start_session(hub, ann, opts)
    {:ok, two} = Hub.start_session(hub, ann, opts)
    {:ok, first} = Hub.schedule(hub, ann, %{base | "session" => one.id})
    {:ok, second} = Hub.schedule(hub, ann, %{base | "session" => two.id})

    assert {:ok, all} = Hub.schedules(hub, ann, nil)
    assert Enum.sort(Enum.map(all, & &1.id)) == Enum.sort([first.id, second.id])
    assert {:ok, [%{id: id1}]} = Hub.schedules(hub, ann, one.id)
    assert id1 == first.id

    assert Hub.schedules(hub, bob, one.id) == {:error, :session_not_found}
    assert Hub.schedules(hub, bob, @missing) == {:error, :session_not_found}
    assert Hub.schedules(hub, ann, @missing) == {:error, :session_not_found}
    assert Hub.schedules(hub, "nobody", nil) == {:error, :unknown_user}
    assert Hub.schedules(hub, bob, nil) == {:ok, []}

    assert Hub.delete_schedule(hub, bob, first.id) == {:error, :unknown_schedule}
    assert Hub.delete_schedule(hub, ann, first.id) == :ok
    assert Hub.delete_schedule(hub, ann, first.id) == {:error, :unknown_schedule}
    assert {:ok, [%{id: id2}]} = Hub.schedules(hub, ann, nil)
    assert id2 == second.id
  end

  test "an exit of the Hub call of a list or a delete is a timeout", context do
    {:ok, config} = Hub.call(context.hub, :authority)
    arg = Map.put(config, :hub, context.hub)
    :ok = stop_supervised(Helyx.Transport.WebSocket)
    :ok = stop_supervised(:hub)

    assert Helyx.Hub.Api.schedules(arg, "anyone", nil) == {:error, :timeout}
    assert Helyx.Hub.Api.delete_schedule(arg, "anyone", @missing) == {:error, :timeout}
  end
end
