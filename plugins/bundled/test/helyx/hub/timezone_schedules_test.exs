defmodule Helyx.Hub.TimezoneSchedulesTest do
  # Local wall-clock schedules in an IANA zone (#915).
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1]

  alias Helyx.{Event, Hub, Message, Session}
  alias Helyx.Hub.{Params, Schedules, Wake}
  alias Helyx.Hub.Store.SQLite
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake

  @moduletag :tmp_dir
  @db Tz.TimeZoneDatabase
  @row_a %{owner: "annxxxxxxxxx", session_id: "S", prompt: "p", at: 100, every: nil, run: 0}
  @row_b %{due_at: 100, next_try_at: 100, last_at: nil, last_outcome: nil, created_at: 1}

  defp unix(iso) do
    {:ok, at, 0} = DateTime.from_iso8601(iso)
    DateTime.to_unix(at)
  end

  defp local(at, zone) do
    {:ok, dt} = at |> DateTime.from_unix!() |> DateTime.shift_zone(zone, @db)
    dt
  end

  defp rule(tz, time, days \\ nil), do: %{timezone: tz, local_time: time, weekdays: days}
  defp next(from_iso, rule), do: Schedules.next_local_run(unix(from_iso), rule, @db)

  defp check(fields) do
    Params.check("hub.schedules.create", Map.merge(%{"session" => "S", "prompt" => "p"}, fields))
  end

  defp schedule_row(id, extra) do
    base = %{id: id, delivery_id: "d" <> id, subscription_id: nil, token_id: ""}
    @row_a |> Map.merge(@row_b) |> Map.merge(base) |> Map.merge(extra)
  end

  test "next_local_run/3 resolves daily, weekday, and DST spring-forward and fall-back rules" do
    kolkata = rule("Asia/Kolkata", "09:00")
    monday = rule("Asia/Kolkata", "09:00", [1])
    friday = rule("Asia/Kolkata", "09:00", [5])
    weekend = rule("Europe/Berlin", "18:15", [6, 7])
    ny_gap = rule("America/New_York", "02:30")

    cases = [
      {"daily same day", "2026-12-11T00:00:00Z", kolkata, "2026-12-11T03:30:00Z"},
      {"daily exact instant", "2026-12-11T03:30:00Z", kolkata, "2026-12-12T03:30:00Z"},
      {"daily 1s before", "2026-12-11T03:29:59Z", kolkata, "2026-12-11T03:30:00Z"},
      {"local date ahead of UTC", "2026-12-11T23:00:00Z", kolkata, "2026-12-12T03:30:00Z"},
      {"weekday Fri->Mon", "2026-12-11T00:00:00Z", monday, "2026-12-14T03:30:00Z"},
      {"weekday same Fri", "2026-12-11T00:00:00Z", friday, "2026-12-11T03:30:00Z"},
      {"weekday next Fri", "2026-12-11T04:00:00Z", friday, "2026-12-18T03:30:00Z"},
      {"weekend Sat", "2026-12-11T00:00:00Z", weekend, "2026-12-12T17:15:00Z"},
      {"weekend Sun", "2026-12-12T17:15:00Z", weekend, "2026-12-13T17:15:00Z"},
      {"spring-forward gap", "2026-03-08T00:00:00Z", ny_gap, "2026-03-08T07:00:00Z"},
      {"after spring-forward", "2026-03-08T07:00:00Z", ny_gap, "2026-03-09T06:30:00Z"}
    ]

    for {label, from, rule, want} <- cases, do: assert(next(from, rule) == unix(want), label)

    gap_dt = local(unix("2026-03-08T07:00:00Z"), "America/New_York")
    assert {gap_dt.hour, gap_dt.minute, gap_dt.zone_abbr} == {3, 0, "EDT"}

    # 2026-11-01 02:00 EDT -> 01:00 EST: 01:30 runs once, at the first instant (05:30Z).
    ny_fall = rule("America/New_York", "01:30")

    runs =
      "2026-10-31T00:00:00Z"
      |> unix()
      |> Stream.iterate(&Schedules.next_local_run(&1, ny_fall, @db))
      |> Enum.take(4)
      |> tl()

    expected = ~w(2026-10-31T05:30:00Z 2026-11-01T05:30:00Z 2026-11-02T06:30:00Z)
    assert runs == Enum.map(expected, &unix/1)
    refute unix("2026-11-01T06:30:00Z") in runs
  end

  test "Wake.outcome/3 advances local rules, fixed periods, and one-shots" do
    at = unix("2026-11-01T05:30:00Z")
    row = Map.merge(%{at: at, every: nil, run: 0}, rule("America/New_York", "01:30"))
    next_run = unix("2026-11-02T06:30:00Z")
    res = Wake.outcome(row, "delivered", at + 5)
    assert %{at: ^next_run, due_at: ^next_run, next_try_at: ^next_run, run: 1} = res
    assert is_binary(res.delivery_id)

    plain = %{at: 1_000, every: 300, run: 0}
    assert %{at: 1_300} = Wake.outcome(plain, "delivered", 1_010)
    ended = Wake.outcome(%{plain | every: nil}, "x", 1_010)
    assert %{delivery_id: nil, next_try_at: nil} = ended
  end

  test "hub.schedules.create computes first run and rejects invalid local rules" do
    now = System.os_time(:second)
    rule_in = %{"timezone" => "Asia/Kolkata", "local_time" => "09:00", "weekdays" => [3, 1, 1]}
    assert {:ok, {"S", f}} = check(rule_in)
    assert %{timezone: "Asia/Kolkata", local_time: "09:00", weekdays: [1, 3], every: nil} = f
    assert f.at > now and f.at <= now + 8 * 86_400

    dt = local(f.at, "Asia/Kolkata")
    assert {dt.hour, dt.minute, dt.second} == {9, 0, 0}
    assert Date.day_of_week(dt) in [1, 3]

    at = now + 3 * 86_400
    utc = %{"at" => at, "timezone" => "UTC", "local_time" => "00:00"}
    assert {:ok, {"S", with_at}} = check(utc)
    assert with_at.at == Schedules.next_local_run(at - 1, rule("UTC", "00:00"), @db)
    assert with_at.at >= at

    ok = %{"timezone" => "America/New_York", "local_time" => "07:45"}
    assert {:ok, _} = check(ok)

    invalid =
      Enum.map(["Mars/Olympus", "", 5, String.duplicate("A", 65)], &%{ok | "timezone" => &1}) ++
        Enum.map(["24:00", "7:45", "07:60", "07:45:00"], &%{ok | "local_time" => &1}) ++
        Enum.map([[], [0], [8], ["mon"]], &Map.put(ok, "weekdays", &1)) ++
        [
          Map.put(ok, "every", 3_600),
          Map.delete(ok, "local_time"),
          Map.delete(ok, "timezone"),
          %{"weekdays" => [1], "at" => now + 60},
          %{}
        ]

    for bad <- invalid, do: assert(check(bad) == :bad_params, inspect(bad))
  end

  test "SQLite persists nullable and local-rule schedule columns", %{tmp_dir: dir} do
    path = Path.join(dir, "hub.db")
    {:ok, db} = SQLite.open(path: path)
    :ok = SQLite.add_user(db, %{id: "annxxxxxxxxx", name: "ann", created_at: 1}, 64, :infinity)
    :ok = SQLite.put_schedule(db, schedule_row("OLD", %{}), 16, 256, :infinity)
    assert {:ok, %{timezone: nil, local_time: nil, weekdays: nil}} = SQLite.schedule(db, "OLD")

    new = schedule_row("NEW", rule("Asia/Kolkata", "09:00", [1, 5]))
    :ok = SQLite.put_schedule(db, new, 16, 256, :infinity)
    assert {:ok, stored} = SQLite.schedule(db, "NEW")
    assert %{timezone: "Asia/Kolkata", local_time: "09:00", weekdays: [1, 5]} = stored

    # Schema enforces (timezone, local_time) pair and NOT NULL token_id on schedules & subscriptions.
    for bad <- [
          schedule_row("HALF_TZ", %{timezone: "Asia/Kolkata", local_time: nil}),
          schedule_row("HALF_TM", %{timezone: nil, local_time: "09:00"}),
          schedule_row("NO_TOK", %{token_id: nil})
        ] do
      assert SQLite.put_schedule(db, bad, 16, 256, :infinity) == {:error, :failed}
    end

    bad_sub = %{
      id: "SUBNO_TOKxxx",
      owner: "annxxxxxxxxx",
      session_id: "S",
      template: "{{payload}}",
      label: "",
      secret: "s",
      created_at: 1,
      last_at: nil,
      last_outcome: nil,
      token_id: nil
    }

    assert SQLite.put_subscription(db, bad_sub, 16, 256, :infinity) == {:error, :failed}
    :ok = SQLite.close(db)

    {:ok, db} = SQLite.open(path: path)
    assert {:ok, [_, _]} = SQLite.schedules(db, "annxxxxxxxxx", nil)
    :ok = SQLite.close(db)
  end

  test "schedule and schedule_list tools accept and format local rules", %{tmp_dir: dir} do
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)
    core = :"core_#{System.unique_integer([:positive])}"
    hub_name = :"hub_#{System.unique_integer([:positive])}"
    plugins = [Fake, Helyx.Tool.Schedule, Helyx.Tool.ScheduleList]

    core_opts = [
      name: core,
      plugins: plugins,
      sessions_dir: data,
      plugin_config: %{coordinator_hubs: %{core => hub_name}}
    ]

    start_supervised!({Helyx.Core, core_opts}, id: :core)

    hub_spec =
      Supervisor.child_spec({Hub, [name: hub_name, core: core, default_owner: "owner"]}, id: :hub)

    hub = start_supervised!(hub_spec)
    {:ok, %{id: ann}} = Hub.add_user(hub, "ann")

    {:ok, target} = Hub.start_session(hub, ann, model: "fake/echo", cwd: dir)
    base = %{"id" => target.id, "prompt" => "standup", "local_time" => "09:30"}
    args = Map.merge(base, %{"timezone" => "Asia/Kolkata", "weekdays" => [1, 2, 3, 4, 5]})

    calls = [
      %ToolCall{id: "c1", name: "schedule", arguments: args},
      %ToolCall{id: "c2", name: "schedule", arguments: %{args | "timezone" => "Nowhere/Land"}},
      %ToolCall{id: "c3", name: "schedule_list", arguments: %{}}
    ]

    :ok = Fake.script(core, "coord", Enum.map(calls, &[&1]) ++ [["Done."]])
    {:ok, session} = Hub.start_session(hub, ann, model: "fake/coord", cwd: dir)
    {:ok, _, _} = Session.subscribe(session)
    :ok = Session.prompt(session, "go")

    [made, refused, listed] =
      for %Event{type: :tool_execution_end, data: %{message: msg}} <- collect_until(:turn_end),
          do: msg

    assert %Message{is_error: false} = made
    assert Message.text(made) =~ "each day at 09:30 Asia/Kolkata on weekdays 1,2,3,4,5"
    assert %Message{is_error: true} = refused
    assert Message.text(refused) =~ "IANA"
    assert Message.text(listed) =~ "09:30 Asia/Kolkata on weekdays 1,2,3,4,5"

    {:ok, [schedule]} = Hub.schedules(hub, ann, target.id)
    assert schedule.timezone == "Asia/Kolkata" and schedule.weekdays == [1, 2, 3, 4, 5]
    dt = local(schedule.at, "Asia/Kolkata")
    assert {dt.hour, dt.minute} == {9, 30} and Date.day_of_week(dt) in 1..5
  end

  test "coordinator model context adds local time only for known zones" do
    {:ok, model} = Helyx.ModelRef.parse("fake/echo")
    opts = [model: model, session_id: "S"]
    ctx = %Helyx.Context{messages: []}
    build = &Helyx.ModelContext.Coordinator.build(ctx, &1 ++ opts).system

    base = build.([])
    assert base =~ "Time: "
    refute base =~ "Local time"
    ist = build.(timezone: "Asia/Kolkata")
    assert [_, iso] = Regex.run(~r/Local time: (\S+) Asia\/Kolkata/, ist)
    assert String.ends_with?(iso, "+05:30")
    refute build.(timezone: "Nowhere/Land") =~ "Local time"
  end
end
