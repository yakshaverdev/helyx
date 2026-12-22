defmodule Helyx.Hub.RulesTest do
  use ExUnit.Case, async: true

  alias Helyx.Hub.{Live, Rules}
  alias Helyx.Hub.Store.SQLite

  setup do
    {:ok, db} = SQLite.open(path: nil)

    for id <- ~w(owner ann bob),
        do: :ok = SQLite.add_user(db, %{id: id, name: id, created_at: 1}, 64, :infinity)

    state = %{
      store: SQLite,
      db: db,
      default_owner_id: "owner",
      server_token: nil,
      core: nil,
      live: %{}
    }

    on_exit(fn -> SQLite.close(db) end)
    %{state: state, db: db, connection: db.db}
  end

  defp row(conn, session, owner, visibility) do
    sql =
      "INSERT INTO records (session_id, owner, cwd, model, active_at, visibility, created_at," <>
        " updated_at) VALUES ('#{session}', '#{owner}', '/w', 'fake/echo', 1, '#{visibility}'," <>
        " 1, 1)"

    :ok = Exqlite.Sqlite3.execute(conn, sql)
  end

  defp insert_rows(conn, prefix, owner, count) do
    :ok = Exqlite.Sqlite3.execute(conn, "BEGIN")

    for n <- 1..count do
      id = prefix <> String.pad_leading(Integer.to_string(n), 11, "0")
      row(conn, id, owner, "private")
    end

    :ok = Exqlite.Sqlite3.execute(conn, "COMMIT")
  end

  defp auth(user, token \\ nil), do: %{user: user, token: token}
  defp handle(state, req), do: Rules.handle(req, :infinity, state)

  defp ask(state, user, kind, session, touch, exists? \\ true),
    do: handle(state, {:session, auth(user), kind, session, exists?, touch})

  test "record ACL matrix and readable filtering", %{state: state, connection: conn} do
    {sh, pr, no} = {"SHAREDxxxxxx", "PRIVATExxxxx", "NOROWxxxxxxx"}
    {nf, snf} = {{:error, :not_found}, {:error, :session_not_found}}
    row(conn, sh, "ann", "hub")
    row(conn, pr, "ann", "private")

    cases =
      [
        {"bob", :read, sh, true, :ok},
        {"bob", :write, sh, true, {:error, :forbidden}},
        {"bob", :resume, sh, true, nf},
        {"ann", :write, sh, true, :ok},
        {"owner", :write, no, true, :ok},
        {"bob", :write, no, true, snf},
        {"owner", :resume, no, false, nf}
      ] ++
        for(
          u <- ~w(bob owner),
          {k, e} <- [read: snf, write: snf, resume: nf],
          do: {u, k, pr, true, e}
        ) ++
        for(u <- ~w(owner bob), k <- [:read, :write], do: {u, k, no, false, snf})

    for {user, kind, session, exists?, expected} <- cases do
      assert ask(state, user, kind, session, nil, exists?) == expected,
             inspect({user, kind, session, exists?})
    end

    ids = [sh, pr, no]
    assert handle(state, {:readable, auth("bob"), ids}) == {:ok, [sh]}
    assert handle(state, {:readable, auth("owner"), ids}) == {:ok, [sh, no]}
  end

  test "a user holds at most 10,000 records across reserve and started",
       %{state: state, db: db, connection: conn} do
    insert_rows(conn, "s", "ann", 9_999)
    state = state |> Map.put(:max_live, 64) |> Live.init()
    first = spawn_link(fn -> Process.sleep(:infinity) end)
    second = spawn_link(fn -> Process.sleep(:infinity) end)

    assert {:ok, state} = Live.reserve(state, "ann", first, true)
    assert Live.reserve(state, "ann", second, true) == {:error, :too_many_records}
    assert {:ok, _} = Live.reserve(state, "owner", second, false)
    state = Live.release(state, first)
    row(conn, "s10000xxxxxx", "ann", "private")
    assert Live.reserve(state, "ann", first, true) == {:error, :too_many_records}

    start = %{session_id: "s10001xxxxxx", cwd: "/w", model: "fake/echo"}
    assert handle(state, {:started, auth("ann"), start}) == {:error, :too_many_records}
    :ok = Exqlite.Sqlite3.execute(conn, "DELETE FROM records WHERE session_id = 's10000xxxxxx'")
    assert handle(state, {:started, auth("ann"), start}) == :ok
    assert {:ok, %{owner: "ann", prompt: ""}} = SQLite.record(db, "s10001xxxxxx")
  end

  test "default owner derived record updates have no row cap",
       %{state: state, db: db, connection: conn} do
    insert_rows(conn, "o", "owner", 10_000)
    found = %{cwd: "/w", model: "fake/echo"}
    update = &handle(state, {:record_update, auth("owner"), &1, found, %{title: "t"}})

    assert {:ok, %{session: "DERIVED1xxxx"}} = update.("DERIVED1xxxx")
    assert {:ok, %{session: "DERIVED2xxxx"}} = update.("DERIVED2xxxx")
    assert {:ok, %{owner: "owner", cwd: "/w"}} = SQLite.record(db, "DERIVED2xxxx")
  end

  test "start validates user cwd bounds and fails cleanly when Core is stopped",
       %{state: state} do
    for {user, bytes, expected} <- [
          {"ann", 4_096, :ok},
          {"ann", 1, :ok},
          {"ann", 0, {:error, :bad_params}},
          {"ann", 4_097, {:error, :bad_params}},
          {"owner", 4_097, :ok}
        ] do
      assert handle(state, {:start, auth(user), bytes}) == expected, "#{user}:#{bytes}"
    end

    start = %{session_id: "NOMODELxxxxx", cwd: "/w", model: nil}
    stopped = %{state | core: :core_that_does_not_run}
    assert handle(stopped, {:started, auth("ann"), start}) == {:error, :failed}
  end

  test "first text sets prompt once; resume bumps active_at; credentials revoke",
       %{state: state, db: db, connection: conn} do
    row(conn, "MINExxxxxxxx", "ann", "private")
    assert ask(state, "ann", :write, "MINExxxxxxxx", {:touch, "first"}) == :ok
    assert ask(state, "ann", :write, "MINExxxxxxxx", {:touch, "second"}) == :ok
    assert {:ok, %{prompt: "first", active_at: at}} = SQLite.record(db, "MINExxxxxxxx")
    assert at > 1
    assert ask(state, "owner", :write, "NOROWxxxxxxx", {:touch, "x"}) == :ok
    assert SQLite.record(db, "NOROWxxxxxxx") == {:error, :not_found}

    :ok = Exqlite.Sqlite3.execute(conn, "UPDATE records SET active_at = 1")
    assert ask(state, "ann", :resume, "MINExxxxxxxx", {:touch, nil}) == :ok
    assert {:ok, %{prompt: "first", active_at: moved}} = SQLite.record(db, "MINExxxxxxxx")
    assert moved > 1

    token = %{id: "TOKENxxxxxxx", user_id: "ann", name: "t", key: "k", created_at: 1}
    :ok = SQLite.add_token(db, token, 16, :infinity)
    assert handle(state, {:credential, auth("ann", "TOKENxxxxxxx")}) == :ok
    assert handle(state, {:credential, auth("bob", "TOKENxxxxxxx")}) == :revoked
    :ok = SQLite.revoke_token(db, :any, "TOKENxxxxxxx", :infinity)
    assert handle(state, {:credential, auth("ann", "TOKENxxxxxxx")}) == :revoked
    assert handle(state, {:credential, auth("nobody")}) == :revoked
  end
end
