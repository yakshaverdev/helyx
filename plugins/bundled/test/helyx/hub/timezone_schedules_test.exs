defmodule Helyx.Hub.TimezoneSchedulesTest do
  # Local wall-clock schedules in an IANA zone (#915). Not async: the tool
  # test reads the application env of `helyx_plugins`.
  use ExUnit.Case, async: false

  import Helyx.Test.Events, only: [collect_until: 1]

  alias Helyx.{Event, Hub, Message, Session}
  alias Helyx.Hub.{Params, Schedules, Wake}
  alias Helyx.Hub.Store.SQLite
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake

  @moduletag :tmp_dir

  @db Tz.TimeZoneDatabase

  defp unix(iso) do
    {:ok, at, 0} = DateTime.from_iso8601(iso)
    DateTime.to_unix(at)
  end

  defp rule(timezone, local_time, weekdays \\ nil),
    do: %{timezone: timezone, local_time: local_time, weekdays: weekdays}

  defp next(from_iso, rule), do: Schedules.next_local_run(unix(from_iso), rule, @db)

  describe "next_local_run/3" do
    test "a daily rule runs at the local time of the zone, strictly after the start" do
      kolkata = rule("Asia/Kolkata", "09:00")

      # 05:30 in Kolkata: the run is the same day, 09:00 IST = 03:30 UTC.
      assert next("2026-12-11T00:00:00Z", kolkata) == unix("2026-12-11T03:30:00Z")
      # At the run itself the next one is the day after.
      assert next("2026-12-11T03:30:00Z", kolkata) == unix("2026-12-12T03:30:00Z")
      assert next("2026-12-11T03:29:59Z", kolkata) == unix("2026-12-11T03:30:00Z")
      # The local date, not the UTC date, decides the day: 23:00 UTC is the next day there.
      assert next("2026-12-11T23:00:00Z", kolkata) == unix("2026-12-12T03:30:00Z")
    end

    test "weekdays keep only those days, 1 is Monday" do
      # 2026-12-11 is a Friday.
      monday = rule("Asia/Kolkata", "09:00", [1])
      assert next("2026-12-11T00:00:00Z", monday) == unix("2026-12-14T03:30:00Z")

      friday = rule("Asia/Kolkata", "09:00", [5])
      assert next("2026-12-11T00:00:00Z", friday) == unix("2026-12-11T03:30:00Z")
      # Past the time on the only weekday: a week on.
      assert next("2026-12-11T04:00:00Z", friday) == unix("2026-12-18T03:30:00Z")

      weekend = rule("Europe/Berlin", "18:15", [6, 7])
      assert next("2026-12-11T00:00:00Z", weekend) == unix("2026-12-12T17:15:00Z")
      assert next("2026-12-12T17:15:00Z", weekend) == unix("2026-12-13T17:15:00Z")
    end

    test "a time in the spring-forward gap runs at the first instant after it" do
      # 2026-03-08 02:00 EST jumps to 03:00 EDT, so 02:30 does not exist.
      new_york = rule("America/New_York", "02:30")
      assert next("2026-03-08T00:00:00Z", new_york) == unix("2026-03-08T07:00:00Z")

      {:ok, local} =
        "2026-03-08T07:00:00Z"
        |> unix()
        |> DateTime.from_unix!()
        |> DateTime.shift_zone(
          "America/New_York",
          @db
        )

      assert {local.hour, local.minute, local.zone_abbr} == {3, 0, "EDT"}
      # The day after has 02:30 again, in EDT.
      assert next("2026-03-08T07:00:00Z", new_york) == unix("2026-03-09T06:30:00Z")
    end

    test "a time that occurs twice at the fall-back runs once, at the first" do
      # 2026-11-01 02:00 EDT falls back to 01:00 EST, so 01:30 occurs at 05:30 and 06:30 UTC.
      new_york = rule("America/New_York", "01:30")

      runs =
        "2026-10-31T00:00:00Z"
        |> unix()
        |> Stream.iterate(&Schedules.next_local_run(&1, new_york, @db))
        |> Enum.take(4)
        |> tl()

      assert runs == [
               unix("2026-10-31T05:30:00Z"),
               unix("2026-11-01T05:30:00Z"),
               unix("2026-11-02T06:30:00Z")
             ]

      refute unix("2026-11-01T06:30:00Z") in runs
    end
  end

  describe "a run of a local schedule" do
    test "the next run comes from the rule, not a fixed period" do
      at = unix("2026-11-01T05:30:00Z")

      row = %{
        at: at,
        every: nil,
        run: 0,
        timezone: "America/New_York",
        local_time: "01:30",
        weekdays: nil
      }

      changes = Wake.outcome(row, "delivered", at + 5)
      next = unix("2026-11-02T06:30:00Z")
      assert %{at: ^next, due_at: ^next, next_try_at: ^next, run: 1} = changes
      assert is_binary(changes.delivery_id)
    end

    test "a schedule without a rule keeps its period and its one run" do
      row = %{at: 1_000, every: 300, run: 0}
      assert %{at: 1_300} = Wake.outcome(row, "delivered", 1_010)
      assert %{delivery_id: nil, next_try_at: nil} = Wake.outcome(%{row | every: nil}, "x", 1_010)
    end
  end

  describe "the params of hub.schedules.create" do
    defp check(fields),
      do:
        Params.check(
          "hub.schedules.create",
          Map.merge(%{"session" => "S", "prompt" => "p"}, fields)
        )

    test "a rule needs no at, and its first run is the next local time" do
      now = System.os_time(:second)

      assert {:ok, {"S", fields}} =
               check(%{
                 "timezone" => "Asia/Kolkata",
                 "local_time" => "09:00",
                 "weekdays" => [3, 1, 1]
               })

      assert fields.timezone == "Asia/Kolkata" and fields.local_time == "09:00"
      assert fields.weekdays == [1, 3]
      assert fields.every == nil
      assert fields.at > now and fields.at <= now + 8 * 86_400

      {:ok, local} =
        fields.at |> DateTime.from_unix!() |> DateTime.shift_zone("Asia/Kolkata", @db)

      assert {local.hour, local.minute, local.second} == {9, 0, 0}
      assert Date.day_of_week(local) in [1, 3]
    end

    test "with at, the first run is the first local time at or after it" do
      at = System.os_time(:second) + 3 * 86_400
      {:ok, {"S", fields}} = check(%{"at" => at, "timezone" => "UTC", "local_time" => "00:00"})
      assert fields.at == Schedules.next_local_run(at - 1, rule("UTC", "00:00"), @db)
      assert fields.at >= at
    end

    test "an unknown zone, a bad time, bad weekdays, and a partial rule are refused" do
      ok = %{"timezone" => "America/New_York", "local_time" => "07:45"}
      assert {:ok, _} = check(ok)

      for bad <- [
            %{ok | "timezone" => "Mars/Olympus"},
            %{ok | "timezone" => ""},
            %{ok | "timezone" => 5},
            %{ok | "timezone" => String.duplicate("A", 65)},
            %{ok | "local_time" => "24:00"},
            %{ok | "local_time" => "7:45"},
            %{ok | "local_time" => "07:60"},
            %{ok | "local_time" => "07:45:00"},
            Map.put(ok, "weekdays", []),
            Map.put(ok, "weekdays", [0]),
            Map.put(ok, "weekdays", [8]),
            Map.put(ok, "weekdays", ["mon"]),
            Map.put(ok, "every", 3_600),
            Map.delete(ok, "local_time"),
            Map.delete(ok, "timezone"),
            %{"weekdays" => [1], "at" => System.os_time(:second) + 60}
          ] do
        assert check(bad) == :bad_params, inspect(bad)
      end

      # A plain schedule still needs at.
      assert check(%{}) == :bad_params
    end
  end

  describe "the SQLite store" do
    defp schedule(id, rule) do
      Map.merge(
        %{
          id: id,
          owner: "annxxxxxxxxx",
          session_id: "S",
          prompt: "p",
          at: 100,
          every: nil,
          run: 0,
          delivery_id: "d" <> id,
          due_at: 100,
          next_try_at: 100,
          last_at: nil,
          last_outcome: nil,
          created_at: 1,
          subscription_id: nil
        },
        rule
      )
    end

    test "a store of version 6 gets the rule columns, null for an old schedule", %{tmp_dir: dir} do
      path = Path.join(dir, "hub.db")
      {:ok, db} = SQLite.open(path: path)
      :ok = SQLite.add_user(db, %{id: "annxxxxxxxxx", name: "ann", created_at: 1}, 64, :infinity)
      :ok = SQLite.put_schedule(db, schedule("OLD", %{}), 16, 256, :infinity)
      :ok = SQLite.close(db)

      {:ok, raw} = Exqlite.Sqlite3.open(path)

      for column <- ~w(timezone local_time weekdays),
          do: :ok = Exqlite.Sqlite3.execute(raw, "ALTER TABLE schedules DROP COLUMN #{column}")

      :ok = Exqlite.Sqlite3.execute(raw, "DROP INDEX IF EXISTS records_owner_active_all")
      :ok = Exqlite.Sqlite3.execute(raw, "PRAGMA user_version = 6")
      :ok = Exqlite.Sqlite3.close(raw)

      {:ok, db} = SQLite.open(path: path)
      assert {:ok, [8]} = SQLite.Query.one(db, "PRAGMA user_version", [])
      assert {:ok, %{timezone: nil, local_time: nil, weekdays: nil}} = SQLite.schedule(db, "OLD")

      new = schedule("NEW", %{timezone: "Asia/Kolkata", local_time: "09:00", weekdays: [1, 5]})
      :ok = SQLite.put_schedule(db, new, 16, 256, :infinity)

      assert {:ok, %{timezone: "Asia/Kolkata", local_time: "09:00", weekdays: [1, 5]}} =
               SQLite.schedule(db, "NEW")

      :ok = SQLite.close(db)

      # It opens again at version 8 with its rows.
      {:ok, db} = SQLite.open(path: path)
      assert {:ok, [_, _]} = SQLite.schedules(db, "annxxxxxxxxx", nil)
      :ok = SQLite.close(db)
    end
  end

  describe "the schedule tools" do
    setup %{tmp_dir: dir} do
      data = Path.join(dir, "data")
      File.mkdir_p!(data)
      File.chmod!(data, 0o700)
      core = :"core_#{System.unique_integer([:positive])}"
      tools = [Helyx.Tool.Schedule, Helyx.Tool.ScheduleList]

      start_supervised!({Helyx.Core, name: core, plugins: [Fake | tools], sessions_dir: data},
        id: :core
      )

      hub =
        start_supervised!(
          Supervisor.child_spec({Hub, [core: core, default_owner: "owner"]}, id: :hub)
        )

      {:ok, %{id: ann}} = Hub.add_user(hub, "ann")
      Application.put_env(:helyx_plugins, :coordinator_hubs, %{core => hub})
      on_exit(fn -> Application.delete_env(:helyx_plugins, :coordinator_hubs) end)

      %{core: core, hub: hub, ann: ann, dir: dir}
    end

    defp call(name, args),
      do: %ToolCall{id: "c#{System.unique_integer([:positive])}", name: name, arguments: args}

    defp coordinate(context, calls) do
      model = "coord_#{System.unique_integer([:positive])}"
      :ok = Fake.script(context.core, model, Enum.map(calls, &[&1]) ++ [["Done."]])
      opts = [model: "fake/#{model}", cwd: context.dir]
      {:ok, session} = Hub.start_session(context.hub, context.ann, opts)
      {:ok, _, _} = Session.subscribe(session)
      :ok = Session.prompt(session, "go")

      for %Event{type: :tool_execution_end, data: %{message: message}} <-
            collect_until(:turn_end),
          do: message
    end

    test "schedule takes a zone, a local time, and weekdays; schedule_list shows them",
         context do
      {:ok, target} =
        Hub.start_session(context.hub, context.ann, model: "fake/echo", cwd: context.dir)

      args = %{
        "id" => target.id,
        "prompt" => "standup",
        "timezone" => "Asia/Kolkata",
        "local_time" => "09:30",
        "weekdays" => [1, 2, 3, 4, 5]
      }

      bad = %{args | "timezone" => "Nowhere/Land"}

      [made, refused, listed] =
        coordinate(context, [
          call("schedule", args),
          call("schedule", bad),
          call("schedule_list", %{})
        ])

      assert %Message{is_error: false} = made
      assert Message.text(made) =~ "each day at 09:30 Asia/Kolkata on weekdays 1,2,3,4,5"
      assert %Message{is_error: true} = refused
      assert Message.text(refused) =~ "IANA"
      assert Message.text(listed) =~ "09:30 Asia/Kolkata on weekdays 1,2,3,4,5"

      {:ok, [schedule]} = Hub.schedules(context.hub, context.ann, target.id)
      assert schedule.timezone == "Asia/Kolkata" and schedule.weekdays == [1, 2, 3, 4, 5]

      {:ok, local} =
        schedule.at |> DateTime.from_unix!() |> DateTime.shift_zone("Asia/Kolkata", @db)

      assert {local.hour, local.minute} == {9, 30}
      assert Date.day_of_week(local) in 1..5
    end
  end

  describe "the coordinator model context" do
    test "a known zone adds the local time beside UTC" do
      {:ok, model} = Helyx.ModelRef.parse("fake/echo")
      opts = [model: model, session_id: "S"]
      context = %Helyx.Context{messages: []}

      system = Helyx.ModelContext.Coordinator.build(context, opts).system
      assert system =~ "Time: "
      refute system =~ "Local time"

      system =
        Helyx.ModelContext.Coordinator.build(context, [timezone: "Asia/Kolkata"] ++ opts).system

      assert [_, local] = Regex.run(~r/Local time: (\S+) Asia\/Kolkata/, system)
      assert String.ends_with?(local, "+05:30")

      system =
        Helyx.ModelContext.Coordinator.build(context, [timezone: "Nowhere/Land"] ++ opts).system

      refute system =~ "Local time"
    end
  end
end
