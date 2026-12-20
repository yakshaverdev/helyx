defmodule Helyx.Hub.Store.SQLiteTest do
  use ExUnit.Case, async: true

  alias Helyx.Hub.Store.SQLite

  @moduletag :tmp_dir

  defp user(name),
    do: %{id: name <> String.duplicate("x", 12 - byte_size(name)), name: name, created_at: 1}

  defp token(id, user_id),
    do: %{id: id, user_id: user_id, name: "t", key: :crypto.hash(:sha256, id), created_at: 1}

  defp peer(name, kind \\ "hands", key \\ nil) do
    %{name: name, kind: kind, public_key: key || :crypto.strong_rand_bytes(32), created_at: 1}
  end

  test "a new file gets mode 0600, schema version 8, and opens again after a close", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "hub.db")
    {:ok, db} = SQLite.open(path: path)
    assert {:ok, %File.Stat{mode: mode}} = File.stat(path)
    assert Bitwise.band(mode, 0o777) == 0o600
    :ok = SQLite.add_user(db, user("ann"), 64, :infinity)
    # WAL journal: the log exists while the store is open, with the mode of the file.
    assert Bitwise.band(File.stat!(path <> "-wal").mode, 0o777) == 0o600
    :ok = SQLite.close(db)

    {:ok, db} = SQLite.open(path: path)
    assert {:ok, [%{name: "ann"}]} = SQLite.users(db)
    :ok = SQLite.close(db)
  end

  test "a file of another schema version stops the open", %{tmp_dir: dir} do
    path = Path.join(dir, "hub.db")
    {:ok, db} = Exqlite.Sqlite3.open(path)
    :ok = Exqlite.Sqlite3.execute(db, "PRAGMA user_version = 9")
    :ok = Exqlite.Sqlite3.close(db)

    assert SQLite.open(path: path) == {:error, {:store_version, 9}}
  end

  test "a store of version 2 opens with its rows and gets the parents and the peers table", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "hub.db")
    version_2(path)

    {:ok, db} = SQLite.open(path: path)
    assert {:ok, [%{name: "ann"}]} = SQLite.users(db)

    assert {:ok, %{session_id: "OLDxxxxxxxxx", parent_id: nil, parent_kind: nil}} =
             SQLite.record(db, "OLDxxxxxxxxx")

    assert SQLite.peers(db) == {:ok, []}

    assert {:ok, [8]} = Helyx.Hub.Store.SQLite.Query.one(db, "PRAGMA user_version", [])

    row = %{
      session_id: "NEWxxxxxxxxx",
      owner: "ann",
      cwd: "/w",
      model: "fake/echo",
      prompt: "",
      active_at: 20,
      created_at: 20,
      parent_id: "PARENTxxxxxx",
      parent_kind: "child"
    }

    assert :ok = SQLite.seen_record(db, row, :infinity)

    assert {:ok, %{parent_id: "PARENTxxxxxx", parent_kind: "child"}} =
             SQLite.record(db, "NEWxxxxxxxxx")

    :ok = SQLite.close(db)
  end

  # A file of version 3, the schema before the peers table.
  defp version_3(path) do
    {:ok, db} = SQLite.open(path: path)
    :ok = SQLite.add_user(db, user("ann"), 64, :infinity)
    :ok = SQLite.close(db)

    {:ok, raw} = Exqlite.Sqlite3.open(path)
    :ok = Exqlite.Sqlite3.execute(raw, "DROP TABLE peers")
    drop_inbox(raw)
    drop_icon(raw)
    drop_schedule_rule(raw)
    drop_owner_active_all(raw)
    :ok = Exqlite.Sqlite3.execute(raw, "PRAGMA user_version = 3")
    :ok = Exqlite.Sqlite3.close(raw)
  end

  test "a store of version 3 opens with its rows and gets the peers table", %{tmp_dir: dir} do
    path = Path.join(dir, "hub.db")
    version_3(path)

    {:ok, db} = SQLite.open(path: path)
    assert {:ok, [%{name: "ann"}]} = SQLite.users(db)
    assert SQLite.peers(db) == {:ok, []}

    assert {:ok, [8]} = Helyx.Hub.Store.SQLite.Query.one(db, "PRAGMA user_version", [])

    :ok = SQLite.close(db)
  end

  # A file of version 4, the schema before the inbox columns, with an archived row.
  defp version_4(path) do
    {:ok, db} = SQLite.open(path: path)
    :ok = SQLite.add_user(db, user("ann"), 64, :infinity)
    :ok = SQLite.put_record(db, record("OLDxxxxxxxxx", "annxxxxxxxxx"), :none, :infinity)
    :ok = SQLite.update_record(db, "OLDxxxxxxxxx", %{archived: true}, :infinity)
    :ok = SQLite.close(db)

    {:ok, raw} = Exqlite.Sqlite3.open(path)
    drop_inbox(raw)
    drop_icon(raw)
    drop_schedule_rule(raw)
    drop_owner_active_all(raw)
    :ok = Exqlite.Sqlite3.execute(raw, "PRAGMA user_version = 4")
    :ok = Exqlite.Sqlite3.close(raw)
  end

  defp drop_inbox(raw) do
    for column <- ~w(pinned snoozed_until settled_at archived_at last_read_seq),
        do: :ok = Exqlite.Sqlite3.execute(raw, "ALTER TABLE records DROP COLUMN #{column}")
  end

  defp drop_icon(raw),
    do: :ok = Exqlite.Sqlite3.execute(raw, "ALTER TABLE projects DROP COLUMN icon")

  defp drop_schedule_rule(raw) do
    for column <- ~w(timezone local_time weekdays),
        do: :ok = Exqlite.Sqlite3.execute(raw, "ALTER TABLE schedules DROP COLUMN #{column}")
  end

  defp drop_owner_active_all(raw),
    do: :ok = Exqlite.Sqlite3.execute(raw, "DROP INDEX IF EXISTS records_owner_active_all")

  # A file of version 5, the schema before the icon of a project, with a project.
  defp version_5(path) do
    {:ok, db} = SQLite.open(path: path)
    :ok = SQLite.add_user(db, user("ann"), 64, :infinity)
    project = %{id: "Pxxxxxxxxxxx", owner: "annxxxxxxxxx", name: "web", icon: nil, created_at: 1}
    :ok = SQLite.put_project(db, project, 64, :infinity)
    :ok = SQLite.close(db)

    {:ok, raw} = Exqlite.Sqlite3.open(path)
    drop_icon(raw)
    drop_schedule_rule(raw)
    drop_owner_active_all(raw)
    :ok = Exqlite.Sqlite3.execute(raw, "PRAGMA user_version = 5")
    :ok = Exqlite.Sqlite3.close(raw)
  end

  test "a store of version 5 gets the icon of a project, null for an old project", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "hub.db")
    version_5(path)

    {:ok, db} = SQLite.open(path: path)
    assert {:ok, [8]} = Helyx.Hub.Store.SQLite.Query.one(db, "PRAGMA user_version", [])
    owner = "annxxxxxxxxx"
    assert {:ok, [%{id: "Pxxxxxxxxxxx", name: "web", icon: nil}]} = SQLite.projects(db, owner)

    assert :ok = SQLite.update_project(db, owner, "Pxxxxxxxxxxx", %{icon: "globe"}, :infinity)
    assert {:ok, %{name: "web", icon: "globe"}} = SQLite.project(db, owner, "Pxxxxxxxxxxx")
    :ok = SQLite.close(db)
  end

  test "a project keeps its icon; an update changes the name, the icon, or both" do
    {:ok, db} = SQLite.open(path: nil)
    :ok = SQLite.add_user(db, user("ann"), 64, :infinity)
    owner = "annxxxxxxxxx"
    a = %{id: "Axxxxxxxxxxx", owner: owner, name: "a", icon: "🚀", created_at: 1}
    b = %{id: "Bxxxxxxxxxxx", owner: owner, name: "b", icon: nil, created_at: 1}
    :ok = SQLite.put_project(db, a, 64, :infinity)
    :ok = SQLite.put_project(db, b, 64, :infinity)
    assert {:ok, [%{name: "a", icon: "🚀"}, %{name: "b", icon: nil}]} = SQLite.projects(db, owner)

    assert :ok = SQLite.update_project(db, owner, a.id, %{name: "c"}, :infinity)
    assert {:ok, %{name: "c", icon: "🚀"}} = SQLite.project(db, owner, a.id)
    assert :ok = SQLite.update_project(db, owner, a.id, %{name: "d", icon: nil}, :infinity)
    assert {:ok, %{name: "d", icon: nil}} = SQLite.project(db, owner, a.id)

    assert SQLite.update_project(db, owner, a.id, %{name: "b", icon: "x"}, :infinity) ==
             {:error, :name_taken}

    assert {:ok, %{name: "d", icon: nil}} = SQLite.project(db, owner, a.id)

    assert SQLite.update_project(db, owner, "AAAAAAAAAAAA", %{icon: "x"}, :infinity) ==
             {:error, :not_found}

    :ok = SQLite.close(db)
  end

  test "a store of version 4 gets the inbox columns; an archived row gets archived_at", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "hub.db")
    version_4(path)

    {:ok, db} = SQLite.open(path: path)
    assert {:ok, [8]} = Helyx.Hub.Store.SQLite.Query.one(db, "PRAGMA user_version", [])

    assert {:ok, %{archived: true, archived_at: at, updated_at: at} = row} =
             SQLite.record(db, "OLDxxxxxxxxx")

    assert %{pinned: false, snoozed_until: nil, settled_at: nil, last_read_seq: 0} = row
    :ok = SQLite.close(db)
  end

  test "organize sets the inbox columns and leaves updated_at; a missing row is not_found" do
    {:ok, db} = SQLite.open(path: nil)
    :ok = SQLite.add_user(db, user("ann"), 64, :infinity)
    :ok = SQLite.put_record(db, record("Sxxxxxxxxxxx", "annxxxxxxxxx"), :none, :infinity)
    changes = %{pinned: true, snoozed_until: 900, settled_at: 50, last_read_seq: 7}

    assert :ok = SQLite.organize_record(db, "Sxxxxxxxxxxx", changes, :infinity)
    assert {:ok, %{updated_at: 10} = row} = SQLite.record(db, "Sxxxxxxxxxxx")
    assert Map.take(row, Map.keys(changes)) == changes

    assert :ok = SQLite.organize_record(db, "Sxxxxxxxxxxx", %{}, :infinity)

    assert SQLite.organize_record(db, "AAAAAAAAAAAA", %{pinned: true}, :infinity) ==
             {:error, :not_found}

    :ok = SQLite.close(db)
  end

  describe "peers" do
    test "the cap is 64 rows: one under, at, and one over" do
      {:ok, db} = SQLite.open(path: nil)

      for n <- 1..63, do: assert(:ok = SQLite.put_peer(db, peer("r#{n}"), 64, :infinity))
      assert :ok = SQLite.put_peer(db, peer("r64"), 64, :infinity)
      assert SQLite.put_peer(db, peer("r65"), 64, :infinity) == {:error, :too_many_peers}
      :ok = SQLite.close(db)
    end

    test "a pairing of a name replaces its key, and a kind is its own row" do
      {:ok, db} = SQLite.open(path: nil)
      new_key = :crypto.strong_rand_bytes(32)

      assert :ok = SQLite.put_peer(db, peer("mac"), 64, :infinity)
      assert :ok = SQLite.put_peer(db, peer("mac", "hands", new_key), 64, :infinity)
      assert {:ok, %{public_key: ^new_key, kind: "hands"}} = SQLite.peer(db, "hands", "mac")

      assert :ok = SQLite.put_peer(db, peer("mac", "client"), 64, :infinity)
      assert {:ok, peers} = SQLite.peers(db)
      assert length(peers) == 2

      assert :ok = SQLite.delete_peer(db, "hands", "mac", :infinity)
      assert SQLite.peer(db, "hands", "mac") == {:error, :not_found}
      assert SQLite.delete_peer(db, "hands", "mac", :infinity) == {:error, :not_found}
      :ok = SQLite.close(db)
    end

    test "a name of 64 bytes is stored, and a name at the cap does not push a row out" do
      {:ok, db} = SQLite.open(path: nil)
      name = String.duplicate("a", 64)

      assert :ok = SQLite.put_peer(db, peer(name), 1, :infinity)
      assert SQLite.put_peer(db, peer("b"), 1, :infinity) == {:error, :too_many_peers}
      assert {:ok, %{name: ^name}} = SQLite.peer(db, "hands", name)
      :ok = SQLite.close(db)
    end
  end

  # A store of version 2, the schema before the parent columns of a record.
  defp version_2(path) do
    {:ok, db} = Exqlite.Sqlite3.open(path)

    :ok =
      Exqlite.Sqlite3.execute(db, """
      PRAGMA user_version = 2;
      CREATE TABLE users (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL UNIQUE,
        created_at INTEGER NOT NULL
      ) STRICT;
      CREATE TABLE records (
        session_id TEXT PRIMARY KEY,
        owner TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        project_id TEXT,
        title TEXT NOT NULL DEFAULT '',
        cwd TEXT NOT NULL,
        model TEXT NOT NULL,
        prompt TEXT NOT NULL DEFAULT '',
        active_at INTEGER NOT NULL,
        visibility TEXT NOT NULL DEFAULT 'private' CHECK (visibility IN ('private', 'hub')),
        archived INTEGER NOT NULL DEFAULT 0 CHECK (archived IN (0, 1)),
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      ) STRICT;
      CREATE TABLE projects (
        id TEXT PRIMARY KEY,
        owner TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        name TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        UNIQUE (owner, name)
      ) STRICT;
      CREATE TABLE schedules (
        id TEXT PRIMARY KEY,
        owner TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        session_id TEXT NOT NULL,
        prompt TEXT NOT NULL,
        at INTEGER NOT NULL,
        every INTEGER,
        run INTEGER NOT NULL DEFAULT 0,
        delivery_id TEXT,
        due_at INTEGER,
        next_try_at INTEGER,
        last_at INTEGER,
        last_outcome TEXT,
        created_at INTEGER NOT NULL,
        subscription_id TEXT
      ) STRICT;
      INSERT INTO users VALUES ('ann', 'ann', 1);
      INSERT INTO records (session_id, owner, cwd, model, active_at, created_at, updated_at)
        VALUES ('OLDxxxxxxxxx', 'ann', '/w', 'fake/echo', 10, 10, 10);
      """)

    :ok = Exqlite.Sqlite3.close(db)
  end

  test "a store in memory ends with its connection" do
    {:ok, db} = SQLite.open(path: nil)
    :ok = SQLite.add_user(db, user("ann"), 64, :infinity)
    :ok = SQLite.close(db)
    {:ok, db} = SQLite.open(path: nil)
    assert SQLite.users(db) == {:ok, []}
    :ok = SQLite.close(db)
  end

  test "a query that cannot run answers :failed" do
    {:ok, db} = SQLite.open(path: nil)
    %{db: connection} = db
    :ok = Exqlite.Sqlite3.execute(connection, "DROP TABLE tokens")
    assert SQLite.tokens(db, "u") == {:error, :failed}
    assert SQLite.add_token(db, token("t1", "u"), 2, :infinity) == {:error, :failed}
    :ok = SQLite.close(db)
  end

  test "a write that ends at or past its deadline rolls back and answers :timeout" do
    {:ok, db} = SQLite.open(path: nil)
    past = System.monotonic_time(:millisecond)
    assert SQLite.add_user(db, user("ann"), 64, past) == {:error, :timeout}
    assert SQLite.users(db) == {:ok, []}

    :ok = SQLite.add_user(db, user("ann"), 64, past + 60_000)
    assert SQLite.add_token(db, token("t1", user("ann").id), 16, past) == {:error, :timeout}
    assert SQLite.tokens(db, user("ann").id) == {:ok, []}
    :ok = SQLite.add_token(db, token("t1", user("ann").id), 16, :infinity)
    assert SQLite.revoke_token(db, :any, "t1", past) == {:error, :timeout}
    assert SQLite.remove_user(db, user("ann").id, past) == {:error, :timeout}
    assert {:ok, %{id: "t1"}} = SQLite.token(db, "t1")
    :ok = SQLite.close(db)
  end

  test "the user cap and the unique name hold in one step" do
    {:ok, db} = SQLite.open(path: nil)
    :ok = SQLite.add_user(db, user("a"), 2, :infinity)
    assert SQLite.add_user(db, %{user("b") | name: "a"}, 2, :infinity) == {:error, :name_taken}
    :ok = SQLite.add_user(db, user("b"), 2, :infinity)
    assert SQLite.add_user(db, user("c"), 2, :infinity) == {:error, :too_many_users}
  end

  test "the token cap, a token of an unknown user, and a revoke scoped to its user" do
    {:ok, db} = SQLite.open(path: nil)
    :ok = SQLite.add_user(db, user("a"), 64, :infinity)
    :ok = SQLite.add_user(db, user("b"), 64, :infinity)
    a = user("a").id
    b = user("b").id

    assert SQLite.add_token(db, token("t1", "nobody"), 2, :infinity) == {:error, :unknown_user}
    :ok = SQLite.add_token(db, token("t1", a), 2, :infinity)
    :ok = SQLite.add_token(db, token("t2", a), 2, :infinity)
    assert SQLite.add_token(db, token("t3", a), 2, :infinity) == {:error, :too_many_tokens}

    assert {:ok, %{user_id: ^a, key: key}} = SQLite.token(db, "t1")
    assert key == :crypto.hash(:sha256, "t1")
    assert {:ok, [%{id: "t1"}, %{id: "t2"}] = infos} = SQLite.tokens(db, a)
    refute Enum.any?(infos, &Map.has_key?(&1, :key))

    # Oldest first, in the order of insert within one second.
    :ok = SQLite.add_token(db, token("zz", b), 4, :infinity)
    :ok = SQLite.add_token(db, token("aa", b), 4, :infinity)
    assert {:ok, [%{id: "zz"}, %{id: "aa"}]} = SQLite.tokens(db, b)

    assert SQLite.revoke_token(db, b, "t1", :infinity) == {:error, :not_found}
    assert SQLite.revoke_token(db, b, "missing", :infinity) == {:error, :not_found}
    assert SQLite.revoke_token(db, a, "t1", :infinity) == :ok
    assert SQLite.token(db, "t1") == {:error, :not_found}
    assert SQLite.revoke_token(db, :any, "t2", :infinity) == :ok
    assert SQLite.revoke_token(db, :any, "t2", :infinity) == {:error, :not_found}
  end

  test "a removed user takes its tokens" do
    {:ok, db} = SQLite.open(path: nil)
    :ok = SQLite.add_user(db, user("a"), 64, :infinity)
    :ok = SQLite.add_token(db, token("t1", user("a").id), 16, :infinity)
    assert SQLite.remove_user(db, user("a").id, :infinity) == :ok
    assert SQLite.token(db, "t1") == {:error, :not_found}
    assert SQLite.remove_user(db, user("a").id, :infinity) == {:error, :not_found}
  end

  test "opens in WAL mode with NORMAL sync, foreign keys, busy timeout, and concurrent opens", %{
    tmp_dir: dir
  } do
    path = Path.join([dir, "nested", "hub.db"])
    {:ok, db1} = SQLite.open(path: path)

    assert {:ok, ["wal"]} = SQLite.Query.one(db1, "PRAGMA journal_mode", [])
    assert {:ok, [1]} = SQLite.Query.one(db1, "PRAGMA synchronous", [])
    assert {:ok, [1]} = SQLite.Query.one(db1, "PRAGMA foreign_keys", [])
    assert {:ok, [5_000]} = SQLite.Query.one(db1, "PRAGMA busy_timeout", [])
    assert {:ok, ["normal"]} = SQLite.Query.one(db1, "PRAGMA locking_mode", [])
    refute File.exists?(path <> ".lock")

    # Concurrent WAL connection can read what db1 writes.
    {:ok, db2} = SQLite.open(path: path)
    :ok = SQLite.add_user(db1, user("ann"), 64, :infinity)
    assert {:ok, [%{name: "ann"}]} = SQLite.users(db2)

    :ok = SQLite.close(db2)
    :ok = SQLite.close(db1)
  end

  test "concurrent opens on a brand-new path all succeed", %{tmp_dir: dir} do
    path = Path.join(dir, "concurrent.db")

    results =
      1..8
      |> Enum.map(fn _ -> Task.async(fn -> SQLite.open(path: path) end) end)
      |> Task.await_many(10_000)

    assert Enum.all?(results, &match?({:ok, _}, &1)), inspect(results)
    for {:ok, db} <- results, do: :ok = SQLite.close(db)
  end

  describe "the row of a session of the feed" do
    defp record(session_id, owner, overrides \\ %{}) do
      Map.merge(
        %{
          session_id: session_id,
          owner: owner,
          cwd: "/w",
          model: "fake/echo",
          prompt: "",
          active_at: 10,
          created_at: 10
        },
        overrides
      )
    end

    test "seen_record inserts a default-owner row and moves model and active_at only" do
      {:ok, db} = SQLite.open(path: nil)
      :ok = SQLite.add_user(db, user("ann"), 64, :infinity)
      :ok = SQLite.add_user(db, user("bob"), 64, :infinity)
      ann = user("ann").id

      link = %{parent_id: "PARENTxxxxxx", parent_kind: "child"}
      first = Map.merge(record("SEENxxxxxxxx", ann), link)
      assert :ok = SQLite.seen_record(db, first, :infinity)

      assert {:ok, row} = SQLite.record(db, "SEENxxxxxxxx")
      assert %{owner: ^ann, cwd: "/w", model: "fake/echo", prompt: "", active_at: 10} = row
      assert row.created_at == 10
      assert %{parent_id: "PARENTxxxxxx", parent_kind: "child"} = row

      :ok = SQLite.update_record(db, "SEENxxxxxxxx", %{title: "mine", labels: ["l"]}, :infinity)

      moved =
        record("SEENxxxxxxxx", user("bob").id, %{model: "b/two", active_at: 20, created_at: 20})

      assert :ok = SQLite.seen_record(db, moved, :infinity)

      assert {:ok, row} = SQLite.record(db, "SEENxxxxxxxx")
      assert %{owner: ^ann, cwd: "/w", model: "b/two", prompt: "", active_at: 20} = row
      assert %{title: "mine", created_at: 10} = row
      # The parent of the row stays.
      assert %{parent_id: "PARENTxxxxxx", parent_kind: "child"} = row
      assert SQLite.labels(db, ["SEENxxxxxxxx"]) == {:ok, %{"SEENxxxxxxxx" => ["l"]}}
      :ok = SQLite.close(db)
    end

    test "the parent pair is set together: a child, a start with a thread, and neither" do
      {:ok, db} = SQLite.open(path: nil)
      :ok = SQLite.add_user(db, user("ann"), 64, :infinity)
      ann = user("ann").id
      %{db: connection} = db

      child =
        Map.merge(record("CHILDxxxxxxx", ann), %{parent_id: "PARENTxxxxxx", parent_kind: "child"})

      :ok = SQLite.seen_record(db, child, :infinity)

      assert {:ok, %{parent_id: "PARENTxxxxxx", parent_kind: "child"}} =
               SQLite.record(db, "CHILDxxxxxxx")

      thread =
        Map.merge(record("THREADxxxxxx", ann), %{parent_id: "SESSIONxxxxx", parent_kind: "thread"})

      :ok = SQLite.put_record(db, thread, 10_000, :infinity)

      assert {:ok, %{parent_id: "SESSIONxxxxx", parent_kind: "thread"}} =
               SQLite.record(db, "THREADxxxxxx")

      plain = record("PLAINxxxxxxx", ann)
      :ok = SQLite.seen_record(db, plain, :infinity)
      assert {:ok, %{parent_id: nil, parent_kind: nil}} = SQLite.record(db, "PLAINxxxxxxx")

      # The schema refuses a pair of one: the store code never writes one.
      assert {:error, _} =
               Exqlite.Sqlite3.execute(
                 connection,
                 "INSERT INTO records (session_id, owner, cwd, model, active_at, created_at, " <>
                   "updated_at, parent_id) VALUES ('HALFxxxxxxxx', '#{ann}', '/w', 'fake/echo', " <>
                   "1, 1, 1, 'PARENTxxxxxx')"
               )

      :ok = SQLite.close(db)
    end

    test "ensure_records inserts the rows that are missing and changes no row that exists" do
      {:ok, db} = SQLite.open(path: nil)
      :ok = SQLite.add_user(db, user("ann"), 64, :infinity)
      ann = user("ann").id
      a = record("Axxxxxxxxxxx", ann, %{cwd: "/a", prompt: "pa"})
      b = record("Bxxxxxxxxxxx", ann, %{cwd: "/b", prompt: "pb", active_at: 20, created_at: 20})

      assert :ok = SQLite.ensure_records(db, [a], :infinity)
      :ok = SQLite.update_record(db, "Axxxxxxxxxxx", %{title: "t"}, :infinity)

      changed = %{a | prompt: "other", model: "b/two", active_at: 99}
      assert :ok = SQLite.ensure_records(db, [changed, b], :infinity)

      assert {:ok, row} = SQLite.record(db, "Axxxxxxxxxxx")
      assert %{prompt: "pa", model: "fake/echo", active_at: 10, title: "t"} = row
      assert {:ok, %{prompt: "pb", active_at: 20, cwd: "/b"}} = SQLite.record(db, "Bxxxxxxxxxxx")
      :ok = SQLite.close(db)
    end

    test "put_record after the feed row of the same start sets the owner of the start" do
      {:ok, db} = SQLite.open(path: nil)
      :ok = SQLite.add_user(db, user("ann"), 64, :infinity)
      :ok = SQLite.add_user(db, user("own"), 64, :infinity)
      ann = user("ann").id
      owner = user("own").id

      # The feed row of the start comes first.
      assert :ok = SQLite.seen_record(db, record("RACExxxxxxxx", owner), :infinity)
      start = record("RACExxxxxxxx", ann, %{active_at: 20, created_at: 20})
      assert :ok = SQLite.put_record(db, start, 10_000, :infinity)

      assert {:ok, %{owner: ^ann, cwd: "/w", model: "fake/echo"}} =
               SQLite.record(db, "RACExxxxxxxx")

      :ok = SQLite.close(db)
    end
  end

  describe "records_owner_active_all index and search_scope" do
    test "a store of version 7 upgrades to version 8 and creates records_owner_active_all", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "hub.db")
      {:ok, db} = SQLite.open(path: path)
      :ok = SQLite.add_user(db, user("ann"), 64, :infinity)
      :ok = SQLite.put_record(db, record("OLDxxxxxxxxx", user("ann").id), :none, :infinity)
      :ok = SQLite.close(db)

      {:ok, raw} = Exqlite.Sqlite3.open(path)
      drop_owner_active_all(raw)
      :ok = Exqlite.Sqlite3.execute(raw, "PRAGMA user_version = 7")
      :ok = Exqlite.Sqlite3.close(raw)

      {:ok, db} = SQLite.open(path: path)
      assert {:ok, [8]} = SQLite.Query.one(db, "PRAGMA user_version", [])

      assert {:ok, [["records_owner_active_all"]]} =
               SQLite.Query.all(
                 db,
                 "SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'records_owner_active_all'",
                 []
               )

      assert {:ok, [%{session_id: "OLDxxxxxxxxx"}]} = SQLite.owned(db, user("ann").id, 10)
      :ok = SQLite.close(db)
    end

    test "owned/3 uses records_owner_active_all without a temp B-tree sort" do
      {:ok, db} = SQLite.open(path: nil)

      {:ok, plan} =
        SQLite.Query.all(
          db,
          "EXPLAIN QUERY PLAN SELECT * FROM records WHERE owner = ?1 " <>
            "ORDER BY active_at DESC, session_id ASC LIMIT ?2",
          ["owner", 50]
        )

      details = Enum.map(plan, &List.last/1)
      assert Enum.any?(details, &String.contains?(&1, "records_owner_active_all"))
      refute Enum.any?(details, &String.contains?(&1, "TEMP B-TREE"))
      :ok = SQLite.close(db)
    end

    test "search_scope/3 avoids scanning records and preserves default/non-default visibility" do
      {:ok, db} = SQLite.open(path: nil)
      owner = user("own")
      ann = user("ann")
      bob = user("bob")
      :ok = SQLite.add_user(db, owner, 64, :infinity)

      # Single-user hub: default owner excludes nothing without enumerating its own records.
      :ok = SQLite.put_record(db, record("OWN_PRIVxxxx", owner.id), :none, :infinity)
      :ok = SQLite.put_record(db, record("OWN_HUBxxxxx", owner.id), :none, :infinity)
      :ok = SQLite.update_record(db, "OWN_HUBxxxxx", %{visibility: "hub"}, :infinity)

      assert SQLite.search_scope(db, owner.id, true) == {:ok, {:except, []}}

      # Add other users with private and shared records.
      :ok = SQLite.add_user(db, ann, 64, :infinity)
      :ok = SQLite.add_user(db, bob, 64, :infinity)

      :ok = SQLite.put_record(db, record("ANN_PRIVxxxx", ann.id), :none, :infinity)
      :ok = SQLite.put_record(db, record("ANN_HUBxxxxx", ann.id), :none, :infinity)
      :ok = SQLite.update_record(db, "ANN_HUBxxxxx", %{visibility: "hub"}, :infinity)
      :ok = SQLite.put_record(db, record("BOB_PRIVxxxx", bob.id), :none, :infinity)

      # Default owner excludes only foreign private records (never its own or shared records).
      assert {:ok, {:except, excluded}} = SQLite.search_scope(db, owner.id, true)
      assert MapSet.new(excluded) == MapSet.new(["ANN_PRIVxxxx", "BOB_PRIVxxxx"])

      # Non-default owners are strictly scoped to their own records + shared 'hub' records.
      assert {:ok, {:only, ann_allowed}} = SQLite.search_scope(db, ann.id, false)

      assert MapSet.new(ann_allowed) ==
               MapSet.new(["ANN_PRIVxxxx", "ANN_HUBxxxxx", "OWN_HUBxxxxx"])

      assert {:ok, {:only, bob_allowed}} = SQLite.search_scope(db, bob.id, false)

      assert MapSet.new(bob_allowed) ==
               MapSet.new(["BOB_PRIVxxxx", "ANN_HUBxxxxx", "OWN_HUBxxxxx"])

      # Default-owner search_scope query does not full-scan records.
      {:ok, plan} =
        SQLite.Query.all(
          db,
          "EXPLAIN QUERY PLAN SELECT r.session_id FROM users u " <>
            "CROSS JOIN records r ON r.owner = u.id WHERE u.id != ?1 AND r.visibility != 'hub'",
          [owner.id]
        )

      details = Enum.map(plan, &List.last/1)
      refute Enum.any?(details, &String.starts_with?(&1, "SCAN records"))
      assert Enum.any?(details, &String.contains?(&1, "SEARCH r USING INDEX"))
      :ok = SQLite.close(db)
    end
  end
end
