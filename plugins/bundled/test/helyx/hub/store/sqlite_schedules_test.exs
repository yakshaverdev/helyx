defmodule Helyx.Hub.Store.SQLiteSchedulesTest do
  use ExUnit.Case, async: true

  alias Helyx.Hub.Store.SQLite

  @moduletag :tmp_dir

  @sched_base %{
    prompt: "p",
    every: nil,
    run: 0,
    last_at: nil,
    last_outcome: nil,
    created_at: 1,
    token_id: ""
  }
  @sub_base %{
    session_id: "S",
    template: "{{payload}}",
    label: "",
    secret: "s",
    created_at: 1,
    token_id: ""
  }

  defp uid(name), do: name <> String.duplicate("x", 12 - byte_size(name))
  defp user(name), do: %{id: uid(name), name: name, created_at: 1}

  defp schedule(id, owner, session, at \\ 100, extra \\ %{}) do
    base = %{id: id, owner: uid(owner), session_id: session, delivery_id: "d" <> id}
    times = %{at: at, due_at: at, next_try_at: at, subscription_id: nil}
    @sched_base |> Map.merge(base) |> Map.merge(times) |> Map.merge(extra)
  end

  defp put_sub(db, id) do
    sub = Map.merge(@sub_base, %{id: id, owner: uid("a"), last_at: nil, last_outcome: nil})
    SQLite.put_subscription(db, sub, 16, 256, :infinity)
  end

  defp put_sched(db, row, {per_session, per_user} \\ {16, 256}),
    do: SQLite.put_schedule(db, row, per_session, per_user, :infinity)

  defp update_sched(db, id, expect, changes),
    do: SQLite.update_schedule(db, id, expect, changes, :infinity)

  defp put_deliv(db, id, sub, at, rate \\ 60) do
    extra = %{subscription_id: sub, delivery_id: "x" <> id, created_at: at}
    SQLite.put_delivery(db, schedule(id, "a", "S", at, extra), 16, rate, 3_600, at, :infinity)
  end

  defp end_row(db, id, outcome \\ "delivered") do
    changes = %{delivery_id: nil, due_at: nil, next_try_at: nil, last_outcome: outcome}
    update_sched(db, id, %{run: 0}, changes)
  end

  defp count(db, sql) do
    {:ok, [n]} = SQLite.Query.one(db, sql, [])
    n
  end

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "helyx.db")
    {:ok, cdb, cstmts} = Helyx.Store.Sqlite.open_and_prepare(path)
    :ok = Helyx.Store.Sqlite.release_and_close(cdb, cstmts)
    {:ok, db} = SQLite.open(path: path)
    :ok = SQLite.add_user(db, user("a"), 64, :infinity)
    :ok = SQLite.add_user(db, user("b"), 64, :infinity)
    on_exit(fn -> SQLite.close(db) end)
    %{db: db}
  end

  test "put_schedule enforces session and user caps atomically", %{db: db} do
    :ok = put_sched(db, schedule("s1", "a", "S1"), {2, 3})
    :ok = put_sched(db, schedule("s2", "a", "S1"), {2, 3})
    assert put_sched(db, schedule("s3", "a", "S1"), {2, 3}) == {:error, :too_many_schedules}

    :ok = put_sched(db, schedule("s3", "a", "S2"), {2, 3})
    assert put_sched(db, schedule("s4", "a", "S3"), {2, 3}) == {:error, :too_many_schedules}

    # Another user's rows count toward the session cap, not their own user cap.
    assert put_sched(db, schedule("s4", "b", "S1"), {2, 3}) == {:error, :too_many_schedules}
    :ok = put_sched(db, schedule("s4", "b", "S3"), {2, 3})

    assert {:ok, [%{id: "s1"}, %{id: "s2"}, %{id: "s3"}]} = SQLite.schedules(db, uid("a"), nil)
    assert {:ok, [%{id: "s3"}]} = SQLite.schedules(db, uid("a"), "S2")
    assert {:ok, []} = SQLite.schedules(db, uid("b"), "S1")
  end

  test "an ended row counts for its own owner but not another user's session cap", %{db: db} do
    :ok = put_sched(db, schedule("s1", "a", "S1"), {1, 3})
    assert put_sched(db, schedule("s2", "b", "S1"), {1, 3}) == {:error, :too_many_schedules}

    :ok = end_row(db, "s1", "refused")
    :ok = put_sched(db, schedule("s2", "b", "S1"), {1, 3})
    assert put_sched(db, schedule("s3", "a", "S1"), {1, 3}) == {:error, :too_many_schedules}
  end

  test "delete_schedule is owner-scoped and remove_user cascades", %{db: db} do
    :ok = put_sched(db, schedule("s1", "a", "S1"))
    assert SQLite.delete_schedule(db, uid("b"), "s1", :infinity) == {:error, :not_found}
    assert {:ok, %{id: "s1"}} = SQLite.schedule(db, "s1")
    assert SQLite.delete_schedule(db, uid("a"), "s1", :infinity) == :ok
    assert SQLite.schedule(db, "s1") == {:error, :not_found}

    :ok = put_sched(db, schedule("s2", "a", "S1"))
    :ok = SQLite.remove_user(db, uid("a"), uid("b"), :infinity)
    assert SQLite.schedule(db, "s2") == {:error, :not_found}
  end

  test "due returns oldest rows up to now within limit and skips nil next_try_at", %{db: db} do
    for {id, at} <- [{"s1", 30}, {"s2", 10}, {"s3", 20}, {"s4", 41}],
        do: :ok = put_sched(db, schedule(id, "a", "S" <> id, at))

    :ok = put_sched(db, schedule("s5", "a", "S5", 100, %{next_try_at: nil}))
    assert {:ok, [%{id: "s2"}, %{id: "s3"}, %{id: "s1"}]} = SQLite.due(db, 40, 64)
    assert {:ok, [%{id: "s2"}, %{id: "s3"}]} = SQLite.due(db, 40, 2)
    assert {:ok, []} = SQLite.due(db, 9, 64)
  end

  test "update_schedule checks expected values including nil and returns stale or timeout",
       %{db: db} do
    :ok = put_sched(db, schedule("s1", "a", "S1"))
    assert update_sched(db, "s1", %{run: 1}, %{next_try_at: 7}) == {:error, :stale}
    assert update_sched(db, "s1", %{run: 0, last_at: nil}, %{next_try_at: 7}) == :ok
    assert {:ok, %{next_try_at: 7}} = SQLite.schedule(db, "s1")

    changes = %{run: 1, last_outcome: "unconfirmed", delivery_id: nil, due_at: nil}
    assert update_sched(db, "s1", %{run: 0, next_try_at: 7}, changes) == :ok
    assert {:ok, stored} = SQLite.schedule(db, "s1")
    assert %{run: 1, last_outcome: "unconfirmed", delivery_id: nil, due_at: nil} = stored
    assert update_sched(db, "gone", %{run: 0}, %{next_try_at: 1}) == {:error, :stale}

    past = System.monotonic_time(:millisecond)
    assert SQLite.update_schedule(db, "s1", %{run: 1}, %{run: 2}, past) == {:error, :timeout}
    assert {:ok, %{run: 1}} = SQLite.schedule(db, "s1")
  end

  test "put_delivery counts in-flight unconfirmed rows toward the pending cap", %{db: db} do
    :ok = put_sub(db, "sub")
    for n <- 1..16, do: :ok = put_deliv(db, "d#{n}", "sub", 1_000)

    # Post-decide state: no delivery_id, still unconfirmed.
    p = %{run: 1, last_outcome: "unconfirmed", delivery_id: nil, due_at: nil, next_try_at: nil}
    :ok = update_sched(db, "d16", %{run: 0}, p)
    assert put_deliv(db, "d17", "sub", 1_000) == {:error, :too_many_pending}

    sql =
      "SELECT count(*) FROM schedules WHERE subscription_id = 'sub' " <>
        "AND (last_outcome IS NULL OR last_outcome = 'unconfirmed')"

    assert count(db, sql) == 16
  end

  test "put_delivery prunes old ended rows and rate-limits the rolling hour", %{db: db} do
    :ok = put_sub(db, "sub1")
    :ok = put_deliv(db, "d0", "sub1", 1_000)
    :ok = end_row(db, "d0")
    :ok = put_deliv(db, "d1", "sub1", 8_201)
    assert SQLite.schedule(db, "d0") == {:error, :not_found}
    assert count(db, "SELECT count(*) FROM schedules WHERE subscription_id = 'sub1'") == 1

    :ok = put_sub(db, "sub2")

    for id <- ["r1", "r2"] do
      :ok = put_deliv(db, id, "sub2", 1_000, 2)
      :ok = end_row(db, id)
    end

    assert put_deliv(db, "r3", "sub2", 1_000, 2) == {:error, :rate_limited}
    :ok = put_deliv(db, "r4", "sub2", 4_601, 2)
    :ok = put_deliv(db, "r5", "sub2", 4_601, 2)
    assert put_deliv(db, "r6", "sub2", 4_601, 2) == {:error, :rate_limited}
  end
end
