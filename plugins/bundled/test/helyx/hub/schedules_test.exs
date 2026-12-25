defmodule Helyx.Hub.SchedulesTest do
  use ExUnit.Case, async: true

  import Helyx.Test.HubWake, only: [now: 0, open: 1, serve: 1, start: 1]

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
    owner = open(context)
    session = start(owner)
    at = now() + 600

    assert %{"result" => %{"schedule" => schedule}} =
             create(owner, session, %{"at" => at, "every" => 3_600, "prompt" => "report"})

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
    assert %{"result" => %{"schedules" => [^schedule]}} = req(owner, "hub.schedules.list", %{})
    by_session = req(owner, "hub.schedules.list", %{"session" => session})
    assert %{"result" => %{"schedules" => [^schedule]}} = by_session

    assert %{"result" => %{}} = req(owner, "hub.schedules.delete", %{"schedule" => id})
    assert %{"result" => %{"schedules" => []}} = req(owner, "hub.schedules.list", %{})
    assert status(req(owner, "hub.schedules.delete", %{"schedule" => id})) == "unknown_schedule"

    for _ <- 1..16, do: assert(status(create(owner, session)) == :ok)
    assert status(create(owner, session)) == "too_many_schedules"
    assert status(create(owner, start(owner))) == :ok
  end

  test "param bounds enforce at, every, prompt size, missing session, and request schemas",
       context do
    owner = open(context)
    session = start(owner)
    max_p = String.duplicate("p", @max_prompt)

    ok_fields = [
      %{"at" => now() + @max_ahead},
      %{"every" => 300},
      %{"every" => 2_678_400},
      %{"prompt" => max_p},
      %{"prompt" => String.duplicate("p", @max_prompt - 2) <> "é"}
    ]

    for f <- ok_fields, do: assert(status(create(owner, session, f)) == :ok, inspect(f))

    bad_fields =
      Enum.map([now() + @max_ahead + 5, now() - 1, "soon"], &%{"at" => &1}) ++
        Enum.map([299, 2_678_401, nil, "daily"], &%{"every" => &1}) ++
        Enum.map(["", 7], &%{"prompt" => &1}) ++ [%{"extra" => 1}]

    for f <- bad_fields, do: assert(status(create(owner, session, f)) == "bad_params", inspect(f))

    for p <- [max_p <> "p", String.duplicate("p", @max_prompt - 1) <> "é"],
        do: assert(status(create(owner, session, %{"prompt" => p})) == "text_too_large")

    assert status(create(owner, @missing)) == "session_not_found"

    assert status(req(owner, "hub.schedules.list", %{"session" => @missing})) ==
             "session_not_found"

    assert status(req(owner, "hub.schedules.create", %{"session" => session, "prompt" => "x"})) ==
             "bad_params"

    assert status(req(owner, "hub.schedules.list", %{"session" => 1})) == "bad_params"
    assert status(req(owner, "hub.schedules.list", %{"other" => "x"})) == "bad_params"
    assert status(req(owner, "hub.schedules.delete", %{})) == "bad_params"
  end

  test "Hub.schedule/2, schedules/2, and delete_schedule/2 enforce bounds and existence",
       context do
    opts = [cwd: File.cwd!(), model: "fake/echo"]
    {:ok, one} = Helyx.Sessions.start(context.core, opts)
    {:ok, two} = Helyx.Sessions.start(context.core, opts)
    hub = context.hub

    base = %{"session" => one.id, "at" => now() + 600, "prompt" => "hi"}
    uid = one.id

    assert {:ok, %{session: ^uid, pending: true, every: nil, prompt: "hi"} = first} =
             Hub.schedule(hub, base)

    assert Hub.schedule(hub, %{base | "session" => @missing}) == {:error, :session_not_found}
    assert Hub.schedule(hub, %{base | "at" => 0}) == {:error, :bad_params}
    assert Hub.schedule(hub, %{base | "prompt" => <<0xFF>>}) == {:error, :bad_params}
    big = String.duplicate("p", @max_prompt + 1)
    assert Hub.schedule(hub, %{base | "prompt" => big}) == {:error, :text_too_large}

    {:ok, second} = Hub.schedule(hub, %{base | "session" => two.id})

    assert {:ok, all} = Hub.schedules(hub, nil)
    assert Enum.sort(Enum.map(all, & &1.id)) == Enum.sort([first.id, second.id])
    assert {:ok, [%{id: id1}]} = Hub.schedules(hub, one.id)
    assert id1 == first.id

    assert Hub.schedules(hub, @missing) == {:error, :session_not_found}
    assert Hub.delete_schedule(hub, first.id) == :ok
    assert Hub.delete_schedule(hub, first.id) == {:error, :unknown_schedule}
    assert {:ok, [%{id: id2}]} = Hub.schedules(hub, nil)
    assert id2 == second.id
  end

  test "an exit of the Hub call of a list or a delete is a timeout", context do
    {:ok, config} = Hub.call(context.hub, :authority)
    arg = Map.put(config, :hub, context.hub)
    :ok = stop_supervised(Helyx.Transport.WebSocket)
    :ok = stop_supervised(:hub)

    assert Helyx.Hub.Api.schedules(arg, nil) == {:error, :timeout}
    assert Helyx.Hub.Api.delete_schedule(arg, @missing) == {:error, :timeout}
  end
end
