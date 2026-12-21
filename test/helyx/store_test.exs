defmodule Helyx.StoreTest do
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias Helyx.{Message, Store, Summary}
  alias Helyx.Session.Id
  alias Helyx.Sessions.Summary, as: SessionSummary
  alias Helyx.Test.SessionFile

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    store = start_supervised!({Store, dir: dir})
    %{store: store, dir: dir}
  end

  test "legacy imports preserve ids, refuse duplicates and roll back corrupt files", %{
    dir: dir,
    store: store
  } do
    id = Id.new()
    file = Path.join(dir, id <> ".jsonl")
    header = %{"type" => "session", "version" => 1, "cwd" => dir, "model" => "fake/echo"}
    message = Message.user("hello", %{kind: :user, id: nil})
    entry = message |> Store.Codec.encode() |> Map.put("ts", "2026-12-08T11:00:00Z")
    data = Enum.map_join([header, entry], "\n", &JSON.encode!/1) <> "\n"
    File.write!(file, data <> "broken")
    assert {:error, :invalid_entry} = Store.import_jsonl(store, file)
    assert {:error, :not_found} = Store.find(store, id)
    File.write!(file, data)
    assert :ok = Store.import_jsonl(store, file)
    assert {:ok, %{messages: [^message]}} = Store.load_session(store, id)
    assert {:error, {:create_failed, :eexist}} = Store.import_jsonl(store, file)
    assert File.read!(file) == data
  end

  describe "WAL setup and schema version" do
    test "opens helyx.db in WAL mode with schema version 3", %{dir: dir} do
      assert File.regular?(Store.db_path(dir))

      {:ok, {:ok, mode, version}} =
        Store.with_db(dir, fn db ->
          {:ok, stmt1} = Sqlite3.prepare(db, "PRAGMA journal_mode")
          {:ok, [[mode]]} = Sqlite3.fetch_all(db, stmt1)
          :ok = Sqlite3.release(db, stmt1)

          {:ok, stmt2} = Sqlite3.prepare(db, "PRAGMA user_version")
          {:ok, [[version]]} = Sqlite3.fetch_all(db, stmt2)
          :ok = Sqlite3.release(db, stmt2)

          {:ok, mode, version}
        end)

      assert mode == "wal"
      assert version == 3
    end

    test "migrating from version 2 to 3 deduplicates legacy message ids and cleans FTS rows", %{
      store: store,
      dir: dir
    } do
      id = Id.new()
      {:ok, handle} = Store.create_session(store, id, "/repo", "test/ok")

      dup_id = Id.new()
      first = %{Message.user("earliest copy") | id: dup_id, origin: %{kind: :user, id: nil}}
      second = %{Message.user("later duplicate") | id: dup_id, origin: %{kind: :user, id: nil}}

      distinct = %{
        Message.user("distinct message")
        | id: Id.new(),
          origin: %{kind: :user, id: nil}
      }

      {:ok, handle} = Store.append_message(handle, first)
      {:ok, _handle} = Store.append_message(handle, distinct)

      stop_supervised!(Store)

      # Downgrade to schema version 2 and insert a legacy duplicate message row.
      {:ok, db} = Sqlite3.open(Store.db_path(dir))

      :ok =
        Sqlite3.execute(db, """
        DROP INDEX idx_session_entries_session_msg_id;
        PRAGMA user_version = 2;
        """)

      {:ok, stmt} =
        Sqlite3.prepare(
          db,
          "INSERT INTO session_entries (session_id, type, timestamp, payload) VALUES (?1, 'message', ?2, ?3)"
        )

      :ok =
        Sqlite3.bind(stmt, [id, "2026-12-08T12:00:00Z", JSON.encode!(Store.Codec.encode(second))])

      {:ok, []} = Sqlite3.fetch_all(db, stmt)
      :ok = Sqlite3.release(db, stmt)
      :ok = Sqlite3.close(db)

      store = start_supervised!({Store, dir: dir})

      assert {:ok, {:ok, [[3]]}} =
               Store.with_db(dir, fn ro ->
                 {:ok, vstmt} = Sqlite3.prepare(ro, "PRAGMA user_version")

                 try do
                   Sqlite3.fetch_all(ro, vstmt)
                 after
                   Sqlite3.release(ro, vstmt)
                 end
               end)

      # Earliest seq row is kept; duplicate later row and its FTS row are removed.
      assert {:ok, resumed} = Store.load_session(store, id, "/repo")
      assert Enum.map(resumed.messages, &Message.text/1) == ["earliest copy", "distinct message"]
      assert Enum.map(resumed.messages, & &1.id) == [dup_id, distinct.id]
      assert {:ok, []} = Store.search(store, "duplicate")
      assert {:ok, [%{session_id: ^id}]} = Store.search(store, "earliest")

      assert {:ok, {:ok, [[2]]}} =
               Store.with_db(dir, fn ro ->
                 {:ok, fts_stmt} =
                   Sqlite3.prepare(
                     ro,
                     "SELECT count(*) FROM session_search WHERE session_id = ?1"
                   )

                 try do
                   :ok = Sqlite3.bind(fts_stmt, [id])
                   Sqlite3.fetch_all(ro, fts_stmt)
                 after
                   Sqlite3.release(ro, fts_stmt)
                 end
               end)

      # Unique partial index now enforces idempotency for subsequent appends.
      {:ok, _} = Store.append_message(resumed.handle, second)
      {:ok, entries} = Store.list_entries(store, session_id: id)
      assert length(entries) == 2
    end

    test "rejects a database with an unknown schema version", %{tmp_dir: tmp} do
      other = Path.join(tmp, "future")
      File.mkdir_p!(other)
      {:ok, db} = Sqlite3.open(Store.db_path(other))
      :ok = Sqlite3.execute(db, "PRAGMA user_version = 99;")
      :ok = Sqlite3.close(db)

      Process.flag(:trap_exit, true)
      assert {:error, {:unknown_version, 99}} = Store.start_link(dir: other)
    end

    test "enforces 0600 permissions on helyx.db and WAL sidecars on create and reopen", %{
      tmp_dir: tmp
    } do
      loose_dir = Path.join(tmp, "loose_sessions")
      File.mkdir!(loose_dir)
      File.chmod!(loose_dir, 0o755)

      store = start_supervised!({Store, dir: loose_dir}, id: :loose_first)
      {:ok, _} = Store.create_session(store, Id.new(), "/repo", "test/ok")

      db_file = Store.db_path(loose_dir)
      assert Bitwise.band(File.stat!(db_file).mode, 0o777) == 0o600

      for suffix <- ["-wal", "-shm"] do
        sidecar = db_file <> suffix

        if File.exists?(sidecar) do
          assert Bitwise.band(File.stat!(sidecar).mode, 0o777) == 0o600
        end
      end

      stop_supervised!(:loose_first)

      # Loosen permissions on helyx.db and any existing sidecars, then verify reopen tightens them.
      File.chmod!(db_file, 0o644)
      wal_file = db_file <> "-wal"
      File.write!(wal_file, "")
      File.chmod!(wal_file, 0o644)

      _reopened = start_supervised!({Store, dir: loose_dir}, id: :loose_second)
      assert Bitwise.band(File.stat!(db_file).mode, 0o777) == 0o600

      for suffix <- ["-wal", "-shm"] do
        sidecar = db_file <> suffix

        if File.exists?(sidecar) do
          assert Bitwise.band(File.stat!(sidecar).mode, 0o777) == 0o600
        end
      end
    end

    test "rejects symlinks at helyx.db or sidecars without modifying target permissions", %{
      tmp_dir: tmp
    } do
      Process.flag(:trap_exit, true)

      target = Path.join(tmp, "target.txt")
      File.write!(target, "keep")
      File.chmod!(target, 0o644)

      db_sym_dir = Path.join(tmp, "db_sym")
      File.mkdir!(db_sym_dir)
      File.ln_s!(target, Store.db_path(db_sym_dir))

      assert {:error, :not_regular} = Store.start_link(dir: db_sym_dir)
      assert Bitwise.band(File.stat!(target).mode, 0o777) == 0o644

      journal_sym_dir = Path.join(tmp, "journal_sym")
      File.mkdir!(journal_sym_dir)
      File.ln_s!(target, Store.db_path(journal_sym_dir) <> "-journal")

      assert {:error, :not_regular} = Store.start_link(dir: journal_sym_dir)
      assert Bitwise.band(File.stat!(target).mode, 0o777) == 0o644
      refute File.exists?(Store.db_path(journal_sym_dir))
    end
  end

  describe "create_session and uniqueness" do
    test "creates a session and rejects duplicate ids with eexist", %{store: store} do
      id = Id.new()
      assert {:ok, %Store{session_id: ^id}} = Store.create_session(store, id, "/repo", "test/ok")

      assert {:error, {:create_failed, :eexist}} =
               Store.create_session(store, id, "/other", "test/ok")

      assert {:ok, %{id: ^id, cwd: "/repo", model: "test/ok", parent: nil}} =
               Store.find(store, id)
    end

    test "persists parent links for child sessions", %{store: store} do
      parent = %{session_id: Id.new(), call_id: "call_1"}
      child_id = Id.child(parent.session_id, parent.call_id)

      assert {:ok, _} = Store.create_session(store, child_id, "/repo", "test/ok", parent)
      assert {:ok, %{parent: ^parent}} = Store.find(store, child_id)
    end
  end

  describe "entries and load_session" do
    test "round-trips messages, model changes, tools, resume ids, compaction, and summary", %{
      store: store
    } do
      id = Id.new()
      {:ok, handle} = Store.create_session(store, id, "/repo", "test/v1")

      u1 = %{Message.user("hello") | id: Id.new(), origin: %{kind: :user, id: nil}}
      call = %Message.ToolCall{id: "c1", name: "bash", arguments: %{"cmd" => "ls"}}

      a1 = %Message{
        id: Id.new(),
        role: :assistant,
        model: "test/v1",
        stop_reason: :tool_use,
        content: [%Message.Thinking{thinking: "hmm"}, %Message.Text{text: "running"}, call],
        usage: %Helyx.Usage{input: 10, output: 5}
      }

      tr = %{Message.tool_result(call, {:ok, "done"}) | id: Id.new()}

      u2 = %{Message.user("next") | id: Id.new(), origin: %{kind: :user, id: nil}}

      {:ok, handle} = Store.append_message(handle, u1)
      {:ok, handle} = Store.append_system_prompt(handle, "sys v1")
      {:ok, handle} = Store.append_system_prompt(handle, "sys v1")
      {:ok, handle} = Store.append_message(handle, a1)
      {:ok, handle} = Store.append_message(handle, tr)
      {:ok, handle} = Store.append_model_change(handle, "test/v2")
      {:ok, handle} = Store.append_tools_change(handle, ["bash", "read"])
      {:ok, handle} = Store.append_resume_id(handle, "claude-code", "res_1")
      {:ok, handle} = Store.append_compaction(handle, "claude-code", :auto, 500, 120, tr.id)
      {:ok, handle} = Store.append_message(handle, u2)

      summary = %Summary{text: "recap", first_kept_id: u2.id, tokens_before: 800}
      {:ok, _handle} = Store.append_summary(handle, summary, u2.id)

      # Deduplicated identical system prompt wrote only one entry.
      {:ok, entries} = Store.list_entries(store, session_id: id)
      assert Enum.count(entries, &(&1.type == "system_prompt")) == 1

      assert {:ok, resumed} = Store.load_session(store, id, "/repo")
      assert resumed.id == id
      assert resumed.cwd == "/repo"
      assert resumed.model == "test/v2"
      assert Enum.map(resumed.messages, & &1.id) == [u1.id, a1.id, tr.id, u2.id]
      assert resumed.activated == ["bash", "read"]
      assert resumed.resume_ids == %{"claude-code" => {"res_1", 1, 1}}
      assert resumed.summary == summary
      assert resumed.compacted == {u2.id, nil}

      # Mismatched cwd returns :not_found.
      assert {:error, :not_found} = Store.load_session(store, id, "/other")
      assert {:error, :invalid_id} = Store.load_session(store, "../bad")
    end

    test "append_message is idempotent on duplicate message ids without duplicating FTS rows or bumping updated_at",
         %{store: store, dir: dir} do
      id = Id.new()
      {:ok, handle} = Store.create_session(store, id, "/repo", "test/ok", nil, now: 1_000)

      msg = %{
        Message.user("idempotent needle")
        | id: Id.new(),
          origin: %{kind: :user, id: nil}
      }

      {:ok, handle} = Store.append_message(handle, msg, now: 1_500)
      assert {:ok, %{updated_at: 1_500}} = Store.find(store, id)

      # Second append with the same message id is a no-op on entries, FTS5, and updated_at.
      {:ok, _handle} = Store.append_message(handle, msg, now: 9_999)

      assert {:ok, [%{type: "message"}]} = Store.list_entries(store, session_id: id)
      assert {:ok, %{updated_at: 1_500}} = Store.find(store, id)
      assert {:ok, %{messages: [^msg]}} = Store.load_session(store, id, "/repo")

      assert {:ok, {:ok, [[1]]}} =
               Store.with_db(dir, fn db ->
                 {:ok, stmt} =
                   Sqlite3.prepare(
                     db,
                     "SELECT count(*) FROM session_search WHERE session_id = ?1"
                   )

                 try do
                   :ok = Sqlite3.bind(stmt, [id])
                   Sqlite3.fetch_all(db, stmt)
                 after
                   Sqlite3.release(db, stmt)
                 end
               end)

      # Appending to a deleted session returns :not_found instead of ignoring the foreign key error.
      assert :ok = Store.delete_session(store, id)
      assert {:error, :not_found} = Store.append_message(handle, %{msg | id: Id.new()})
    end

    test "rejects duplicate message ids and unknown entry types on load", %{
      store: store,
      tmp_dir: tmp
    } do
      id2 = Id.new()
      {:ok, _} = Store.create_session(store, id2, "/repo", "test/ok")
      :ok = Store.append_entry(store, id2, "bogus", %{"type" => "bogus"})
      assert {:error, {:invalid_entry, reason2}} = Store.load_session(store, id2)
      assert reason2 =~ "never produces"

      # Even if a corrupt DB somehow lacks the unique index and contains duplicate ids,
      # load_session rejects it.
      corrupt_dir = Path.join(tmp, "corrupt_dup")
      corrupt_store = start_supervised!({Store, dir: corrupt_dir}, id: :corrupt_dup_store)
      id = Id.new()
      {:ok, _} = Store.create_session(corrupt_store, id, "/repo", "test/ok")
      msg_id = Id.new()
      m = %{Message.user("dup") | id: msg_id, origin: %{kind: :user, id: nil}}
      payload = JSON.encode!(Helyx.Store.Codec.encode(m))

      :ok = Store.execute(corrupt_store, "DROP INDEX idx_session_entries_session_msg_id")

      sql =
        "INSERT INTO session_entries (session_id, type, timestamp, payload) VALUES (?1, 'message', ?2, ?3)"

      :ok = Store.execute(corrupt_store, sql, [id, "2026-12-08T11:00:00Z", payload])
      :ok = Store.execute(corrupt_store, sql, [id, "2026-12-08T11:00:01Z", payload])

      assert {:error, {:invalid_entry, reason}} = Store.load_session(corrupt_store, id)
      assert reason =~ "repeats the id"
    end
  end

  describe "pick and list_saved" do
    test "skips empty and child sessions, paginates stably by (updated_at, id)", %{store: store} do
      # Empty session (no messages) — excluded from list_saved and pick.
      empty = Id.new()
      {:ok, _} = Store.create_session(store, empty, "/repo", "test/ok", nil, now: 9_999)

      # Child session with messages — excluded from list_saved and pick.
      child = Id.child(empty, "c1")
      parent = %{session_id: empty, call_id: "c1"}
      {:ok, ch} = Store.create_session(store, child, "/repo", "test/ok", parent, now: 9_999)

      SessionFile.append_message(ch, Message.user("child prompt"), now: 9_999)

      # Real top-level sessions.
      s1 = Id.new()
      {:ok, h1} = Store.create_session(store, s1, "/repo", "test/a", nil, now: 1_000)
      SessionFile.append_message(h1, Message.user("first"), now: 1_000)

      s2 = Id.new()
      {:ok, h2} = Store.create_session(store, s2, "/other", "test/b", nil, now: 2_000)
      SessionFile.append_message(h2, Message.user("second"), now: 2_000)

      s3 = Id.new()
      {:ok, h3} = Store.create_session(store, s3, "/repo", "test/c", nil, now: 3_000)
      SessionFile.append_message(h3, Message.user("third"), now: 3_000)
      {:ok, _} = Store.append_model_change(h3, "test/c2")

      assert {:ok, ^s3, "/repo"} = Store.pick(store, "/repo")
      assert {:ok, ^child, "/repo"} = Store.pick(store, nil, id: child)

      assert {:ok,
              [
                %SessionSummary{id: ^s3, model: "test/c2", prompt: "third"},
                %SessionSummary{id: ^s2}
              ], next} =
               Store.list_saved(store, :all, 2)

      assert is_binary(next)
      [mtime_str, cursor_id] = String.split(next, ":")
      cursor = {String.to_integer(mtime_str), cursor_id}

      assert {:ok, [%SessionSummary{id: ^s1, prompt: "first"}], nil} =
               Store.list_saved(store, :all, 2, cursor)

      assert {:ok, [%{id: ^s3}, %{id: ^s1}], nil} = Store.list_saved(store, "/repo", 10)
    end
  end

  describe "export_jsonl and export_markdown" do
    test "exports a session to valid JSONL and Markdown", %{store: store} do
      id = Id.new()
      {:ok, handle} = Store.create_session(store, id, "/repo", "test/ok")
      handle = SessionFile.append_message(handle, Message.user("hello world"))

      assistant = %Message{
        id: Id.new(),
        role: :assistant,
        model: "test/ok",
        stop_reason: :end_turn,
        content: [%Message.Text{text: "hi there"}]
      }

      {:ok, _} = Store.append_message(handle, assistant)

      assert {:ok, jsonl} = Store.export_jsonl(store, id)
      lines = jsonl |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)

      assert [
               %{
                 "type" => "session",
                 "version" => 1,
                 "id" => ^id,
                 "cwd" => "/repo",
                 "model" => "test/ok"
               },
               %{"type" => "message", "role" => "user"},
               %{"type" => "message", "role" => "assistant"}
             ] = lines

      assert {:ok, md} = Store.export_markdown(store, id)
      assert md =~ "# Session #{id}"
      assert md =~ "## User"
      assert md =~ "hello world"
      assert md =~ "## Assistant"
      assert md =~ "hi there"

      assert {:error, :not_found} = Store.export_jsonl(store, Id.new())
      assert {:error, :not_found} = Store.export_markdown(store, Id.new())
    end
  end

  describe "search" do
    defp assistant(text),
      do: %Message{
        id: Id.new(),
        role: :assistant,
        model: "test/ok",
        stop_reason: :end_turn,
        content: [%Message.Text{text: text}]
      }

    test "finds sessions by the words of their messages, one hit per session", %{store: store} do
      s1 = Id.new()
      {:ok, h1} = Store.create_session(store, s1, "/repo", "test/a", nil, now: 1_000)
      h1 = SessionFile.append_message(h1, Message.user("fix the flaky websocket test"))
      {:ok, _} = Store.append_message(h1, assistant("the websocket reconnects too early"))

      s2 = Id.new()
      {:ok, h2} = Store.create_session(store, s2, "/other", "test/b", nil, now: 2_000)
      SessionFile.append_message(h2, Message.user("rename the websocket module"))

      s3 = Id.new()
      {:ok, h3} = Store.create_session(store, s3, "/repo", "test/c")
      call = %Message.ToolCall{id: "c1", name: "bash", arguments: %{}}

      {:ok, h3} =
        Store.append_message(h3, %{Message.tool_result(call, {:ok, "websocket"}) | id: Id.new()})

      SessionFile.append_message(h3, Message.user("unrelated"))

      assert {:ok, hits} = Store.search(store, "websocket")
      assert hits |> Enum.map(& &1.session_id) |> Enum.sort() == Enum.sort([s1, s2])

      assert {:ok, [%{session_id: ^s1, cwd: "/repo", model: "test/a", snippet: snippet}]} =
               Store.search(store, "WebSocket flaky", cwd: "/repo")

      assert snippet =~ "flaky websocket"
      assert {:ok, [_]} = Store.search(store, "websocket", limit: 1)
      assert {:ok, []} = Store.search(store, ~s(missing "quote" AND -x*))
      assert {:ok, []} = Store.search(store, "websocket", scope: {:only, []})

      assert {:ok, [%{session_id: ^s1}]} =
               Store.search(store, "websocket", scope: {:except, [s2]})
    end

    test "rejects an empty query and a limit out of range", %{store: store} do
      assert {:error, :invalid_query} = Store.search(store, "  ")
      assert {:error, :invalid_query} = Store.search(store, String.duplicate("a", 1_001))
      assert {:error, :invalid_limit} = Store.search(store, "x", limit: 0)
      assert {:error, :invalid_limit} = Store.search(store, "x", limit: 101)
    end

    test "a version 1 database gains the index of its saved messages", %{store: store, dir: dir} do
      id = Id.new()
      {:ok, handle} = Store.create_session(store, id, "/repo", "test/ok")
      SessionFile.append_message(handle, Message.user("before the migration"))

      stop_supervised!(Store)

      {:ok, db} = Sqlite3.open(Store.db_path(dir))

      :ok =
        Sqlite3.execute(db, """
        DROP TRIGGER session_search_insert;
        DROP TRIGGER session_search_delete;
        DROP TABLE session_search;
        PRAGMA user_version = 1;
        """)

      :ok = Sqlite3.close(db)

      store = start_supervised!({Store, dir: dir})
      assert {:ok, [%{session_id: ^id}]} = Store.search(store, "migration")
    end
  end

  describe "concurrent WAL reads" do
    test "with_db reads concurrently while store writes", %{store: store, dir: dir} do
      id = Id.new()
      {:ok, handle} = Store.create_session(store, id, "/repo", "test/ok")
      SessionFile.append_message(handle, Message.user("seed"))

      writer =
        Task.async(fn ->
          Enum.each(1..20, fn i ->
            SessionFile.append_message(handle, Message.user("msg #{i}"))
          end)
        end)

      readers =
        for _ <- 1..4 do
          Task.async(fn ->
            Enum.each(1..10, fn _ ->
              assert {:ok, {:ok, sessions}} = Store.with_db(dir, &Store.list_sessions/1)
              assert Enum.any?(sessions, &(&1.id == id))
            end)
          end)
        end

      Task.await_many([writer | readers], 10_000)

      {:ok, entries} = Store.list_entries(store, session_id: id)
      assert length(entries) == 21
    end

    test "list_saved, load_session, and search do not block behind a busy Store writer", %{
      store: store
    } do
      id = Id.new()
      {:ok, handle} = Store.create_session(store, id, "/repo", "test/ok")
      SessionFile.append_message(handle, Message.user("nonblocking wal query"))

      :ok = :sys.suspend(store)

      try do
        assert {:ok, [%SessionSummary{id: ^id}], nil} = Store.list_saved(store, :all, 10)
        assert {:ok, %{id: ^id, messages: [_]}} = Store.load_session(store, id, "/repo")
        assert {:ok, [%{session_id: ^id}]} = Store.search(store, "nonblocking")
      after
        :ok = :sys.resume(store)
      end

      assert {:ok, %{id: ^id, cwd: "/repo"}} = Store.find(store, id)
    end

    test "load_session reads metadata and entries in a single snapshot under concurrent delete",
         %{
           store: store
         } do
      ids =
        for i <- 1..15 do
          id = Id.new()
          {:ok, handle} = Store.create_session(store, id, "/repo", "test/ok")
          handle = SessionFile.append_message(handle, Message.user("msg #{i}a"))
          SessionFile.append_message(handle, Message.user("msg #{i}b"))
          id
        end

      deleter =
        Task.async(fn ->
          Enum.each(ids, &Store.delete_session(store, &1))
        end)

      readers =
        for _ <- 1..3 do
          Task.async(fn ->
            for _ <- 1..5, id <- ids do
              case Store.load_session(store, id, "/repo") do
                {:ok, %{messages: [_, _]}} -> :ok
                {:error, :not_found} -> :ok
                other -> flunk("inconsistent load_session result: #{inspect(other)}")
              end
            end
          end)
        end

      Task.await_many([deleter | readers], 10_000)
    end

    test "in-memory stores fall back to the GenServer for reads" do
      mem = start_supervised!({Store, path: ":memory:"}, id: :memory_store)
      id = Id.new()
      {:ok, handle} = Store.create_session(mem, id, "/repo", "test/ok")
      SessionFile.append_message(handle, Message.user("memory fallback query"))

      assert {:ok, %{id: ^id}} = Store.find(mem, id)
      assert {:ok, [%SessionSummary{id: ^id}], nil} = Store.list_saved(mem, :all, 10)
      assert {:ok, %{id: ^id, messages: [_]}} = Store.load_session(mem, id, "/repo")
      assert {:ok, [%{session_id: ^id}]} = Store.search(mem, "fallback")
    end
  end

  describe "resilience and retention" do
    test "unencodable payload fails in the caller without crashing the Store process", %{
      store: store
    } do
      id = Id.new()
      {:ok, handle} = Store.create_session(store, id, "/repo", "test/ok")

      assert_raise Protocol.UndefinedError, fn ->
        Store.append_entry(store, id, "hook", %{"bad" => self()})
      end

      assert Process.alive?(store)
      SessionFile.append_message(handle, Message.user("still writable"))
      assert {:ok, %{messages: [_]}} = Store.load_session(store, id)
    end

    test "load_session seeds system_hash so resuming writes no duplicate system_prompt", %{
      store: store
    } do
      id = Id.new()
      {:ok, handle} = Store.create_session(store, id, "/repo", "test/ok")
      {:ok, _} = Store.append_system_prompt(handle, "same prompt")

      {:ok, resumed} = Store.load_session(store, id, "/repo")
      {:ok, resumed_handle} = Store.append_system_prompt(resumed.handle, "same prompt")

      {:ok, entries} = Store.list_entries(store, session_id: id)
      assert Enum.count(entries, &(&1.type == "system_prompt")) == 1

      {:ok, _} = Store.append_system_prompt(resumed_handle, "updated prompt")
      {:ok, entries2} = Store.list_entries(store, session_id: id)
      assert Enum.count(entries2, &(&1.type == "system_prompt")) == 2

      {:ok, resumed2} = Store.load_session(store, id, "/repo")
      {:ok, resumed2_handle} = Store.append_system_prompt(resumed2.handle, "updated prompt")
      {:ok, entries3} = Store.list_entries(store, session_id: id)
      assert Enum.count(entries3, &(&1.type == "system_prompt")) == 2

      # Nil system prompts are also deduplicated across resume.
      {:ok, _} = Store.append_system_prompt(resumed2_handle, nil)
      {:ok, resumed3} = Store.load_session(store, id, "/repo")
      {:ok, _} = Store.append_system_prompt(resumed3.handle, nil)
      {:ok, entries4} = Store.list_entries(store, session_id: id)
      assert Enum.count(entries4, &(&1.type == "system_prompt")) == 3
    end

    test "delete_session removes the session, its entries, and its FTS rows", %{
      store: store,
      dir: dir
    } do
      s1 = Id.new()
      {:ok, h1} = Store.create_session(store, s1, "/repo", "test/ok")
      SessionFile.append_message(h1, Message.user("ephemeral needle"))

      s2 = Id.new()
      {:ok, h2} = Store.create_session(store, s2, "/repo", "test/ok")
      SessionFile.append_message(h2, Message.user("keeper needle"))

      assert {:ok, [%{session_id: ^s1}]} = Store.search(store, "ephemeral")
      assert :ok = Store.delete_session(store, s1)

      assert {:error, :not_found} = Store.find(store, s1)
      assert {:ok, []} = Store.list_entries(store, session_id: s1)
      assert {:ok, []} = Store.search(store, "ephemeral")

      assert {:ok, {:ok, [[0]]}} =
               Store.with_db(dir, fn db ->
                 {:ok, stmt} =
                   Sqlite3.prepare(
                     db,
                     "SELECT count(*) FROM session_search WHERE session_id = ?1"
                   )

                 try do
                   :ok = Sqlite3.bind(stmt, [s1])
                   Sqlite3.fetch_all(db, stmt)
                 after
                   Sqlite3.release(db, stmt)
                 end
               end)

      # Other sessions stay intact.
      assert {:ok, %{id: ^s2}} = Store.find(store, s2)
      assert {:ok, [%{session_id: ^s2}]} = Store.search(store, "keeper")

      # Missing and invalid ids return explicit errors.
      assert {:error, :not_found} = Store.delete_session(store, s1)
      assert {:error, :invalid_id} = Store.delete_session(store, "../bad")
    end

    test "delete_session cascades to child and grandchild sessions, their entries, and FTS rows",
         %{store: store, dir: dir} do
      parent_id = Id.new()
      {:ok, ph} = Store.create_session(store, parent_id, "/repo", "test/ok")
      SessionFile.append_message(ph, Message.user("parent cascade needle"))

      child_parent = %{session_id: parent_id, call_id: "c1"}
      child_id = Id.child(parent_id, "c1")
      {:ok, ch} = Store.create_session(store, child_id, "/repo", "test/ok", child_parent)
      SessionFile.append_message(ch, Message.user("child cascade needle"))

      grandchild_parent = %{session_id: child_id, call_id: "c2"}
      grandchild_id = Id.child(child_id, "c2")

      {:ok, gch} =
        Store.create_session(store, grandchild_id, "/repo", "test/ok", grandchild_parent)

      SessionFile.append_message(gch, Message.user("grandchild cascade needle"))

      assert :ok = Store.delete_session(store, parent_id)

      for id <- [parent_id, child_id, grandchild_id] do
        assert {:error, :not_found} = Store.find(store, id)
        assert {:ok, []} = Store.list_entries(store, session_id: id)
      end

      assert {:ok, {:ok, [[0]]}} =
               Store.with_db(dir, fn db ->
                 {:ok, stmt} =
                   Sqlite3.prepare(
                     db,
                     "SELECT count(*) FROM session_search WHERE session_id IN (?1, ?2, ?3)"
                   )

                 try do
                   :ok = Sqlite3.bind(stmt, [parent_id, child_id, grandchild_id])
                   Sqlite3.fetch_all(db, stmt)
                 after
                   Sqlite3.release(db, stmt)
                 end
               end)
    end

    test "delete_session returns :not_found without removing children of a missing parent",
         %{store: store} do
      missing_parent = Id.new()
      parent = %{session_id: missing_parent, call_id: "call_1"}
      child_id = Id.child(missing_parent, "call_1")

      {:ok, _} = Store.create_session(store, child_id, "/repo", "test/ok", parent)

      assert {:error, :not_found} = Store.delete_session(store, missing_parent)
      assert {:ok, _} = Store.find(store, child_id)
    end
  end
end
