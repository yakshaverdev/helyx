defmodule Helyx.Hub.RulesTest do
  use ExUnit.Case, async: true

  alias Helyx.Hub.{Live, Rules}
  alias Helyx.Hub.Store.SQLite

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "helyx.db")
    {:ok, cdb, cstmts} = Helyx.Store.Sqlite.open_and_prepare(path)
    :ok = Helyx.Store.Sqlite.release_and_close(cdb, cstmts)
    {:ok, db} = SQLite.open(path: path)

    for id <- ~w(owner ann bob),
        do: :ok = SQLite.add_user(db, %{id: id, name: id, created_at: 1}, 64, :infinity)

    :ok = SQLite.sync_sessions(db, "owner")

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

  defp session(conn, id) do
    sql =
      "INSERT INTO sessions (id, cwd, model, created_at, updated_at) " <>
        "VALUES ('#{id}', '/w', 'fake/echo', 1, 1)"

    :ok = Exqlite.Sqlite3.execute(conn, sql)
  end

  defp row(conn, id, owner, visibility) do
    session(conn, id)

    sql =
      "UPDATE records SET owner = '#{owner}', visibility = '#{visibility}', updated_at = 1 " <>
        "WHERE session_id = '#{id}'"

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

  defp ask(state, user, kind, session_id),
    do: handle(state, {:session, auth(user), kind, session_id})

  test "record ACL matrix and readable filtering", %{state: state, connection: conn} do
    {sh, pr, no, missing} = {"SHAREDxxxxxx", "PRIVATExxxxx", "NOROWxxxxxxx", "MISSINGxxxxx"}
    {nf, snf} = {{:error, :not_found}, {:error, :session_not_found}}
    row(conn, sh, "ann", "hub")
    row(conn, pr, "ann", "private")
    session(conn, no)

    cases =
      [
        {"bob", :read, sh, :ok},
        {"bob", :write, sh, {:error, :forbidden}},
        {"bob", :resume, sh, nf},
        {"ann", :write, sh, :ok},
        {"owner", :write, no, :ok},
        {"bob", :write, no, snf},
        {"owner", :resume, missing, nf}
      ] ++
        for(
          u <- ~w(bob owner),
          {k, e} <- [read: snf, write: snf, resume: nf],
          do: {u, k, pr, e}
        ) ++
        for(u <- ~w(owner bob), k <- [:read, :write], do: {u, k, missing, snf})

    for {user, kind, id, expected} <- cases do
      assert ask(state, user, kind, id) == expected, inspect({user, kind, id})
    end

    ids = [sh, pr, no, missing]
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

    session(conn, "s10001xxxxxx")
    start = %{session_id: "s10001xxxxxx"}
    assert handle(state, {:started, auth("ann"), start}) == {:error, :too_many_records}
    :ok = Exqlite.Sqlite3.execute(conn, "DELETE FROM sessions WHERE id = 's10000xxxxxx'")
    assert handle(state, {:started, auth("ann"), start}) == :ok
    assert {:ok, %{owner: "ann", prompt: ""}} = SQLite.record(db, "s10001xxxxxx")
  end

  test "default owner derived record updates have no row cap",
       %{state: state, db: db, connection: conn} do
    insert_rows(conn, "o", "owner", 10_000)
    session(conn, "DERIVED1xxxx")
    session(conn, "DERIVED2xxxx")
    update = &handle(state, {:record_update, auth("owner"), &1, %{title: "t"}})

    assert {:ok, %{session: "DERIVED1xxxx"}} = update.("DERIVED1xxxx")
    assert {:ok, %{session: "DERIVED2xxxx"}} = update.("DERIVED2xxxx")
    assert {:ok, %{owner: "owner", cwd: "/w"}} = SQLite.record(db, "DERIVED2xxxx")
  end

  test "start validates user cwd bounds, unread reset retry, and credentials revoke",
       %{state: state, db: db, connection: conn} do
    for {user, bytes, expected} <- [
          {"ann", nil, :ok},
          {"ann", 4_096, :ok},
          {"ann", 1, :ok},
          {"ann", 0, {:error, :bad_params}},
          {"ann", 4_097, {:error, :bad_params}},
          {"owner", nil, :ok},
          {"owner", 4_097, :ok}
        ] do
      assert handle(state, {:start, auth(user), bytes}) == expected, "#{user}:#{bytes}"
    end

    # A failed reset_read_seq keeps unread true and retries on the next turn_end until cleared.
    session(conn, "RETRYxxxxxxx")
    :ok = SQLite.organize_record(db, "RETRYxxxxxxx", %{last_read_seq: 50}, :infinity)
    past = System.monotonic_time(:millisecond) - 1
    rstate = Map.put(state, :ends, %{})
    rstate = Helyx.Hub.Records.turn_end(rstate, "RETRYxxxxxxx", "inst2", 5, past)
    assert {:ok, %{unread: true}} = handle(rstate, {:record_get, auth("owner"), "RETRYxxxxxxx"})

    rstate = Helyx.Hub.Records.turn_end(rstate, "RETRYxxxxxxx", "inst2", 10, :infinity)

    assert {:ok, %{unread: true, last_read_seq: 0}} =
             handle(rstate, {:record_get, auth("owner"), "RETRYxxxxxxx"})

    # Explicit mark_read while pending immediately clears unread.
    :ok = SQLite.organize_record(db, "RETRYxxxxxxx", %{last_read_seq: 50}, :infinity)
    pstate = Helyx.Hub.Records.turn_end(rstate, "RETRYxxxxxxx", "inst3", 3, past)

    assert {:ok, %{unread: false, last_read_seq: 3}} =
             handle(pstate, {:record_organize, auth("owner"), "RETRYxxxxxxx", {:mark_read, nil}})

    token = %{id: "TOKENxxxxxxx", user_id: "ann", name: "t", key: "k", created_at: 1}
    :ok = SQLite.add_token(db, token, 16, :infinity)
    assert handle(state, {:credential, auth("ann", "TOKENxxxxxxx")}) == :ok
    assert handle(state, {:credential, auth("bob", "TOKENxxxxxxx")}) == :revoked
    :ok = SQLite.revoke_token(db, :any, "TOKENxxxxxxx", :infinity)
    assert handle(state, {:credential, auth("ann", "TOKENxxxxxxx")}) == :revoked
    assert handle(state, {:credential, auth("nobody")}) == :revoked
  end
end
