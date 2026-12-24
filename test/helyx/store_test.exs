defmodule Helyx.StoreTest do
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias Helyx.{Message, Store, Summary}
  alias Helyx.Session.Id
  alias Helyx.Sessions.Summary, as: SessionSummary
  alias Helyx.Test.SessionFile

  @moduletag :tmp_dir

  @insert_msg_sql "INSERT INTO session_entries (session_id, type, timestamp, payload) " <>
                    "VALUES (?1, 'message', ?2, ?3)"

  setup %{tmp_dir: dir}, do: %{store: start_supervised!({Store, dir: dir}), dir: dir}

  defp user_msg(text, id \\ Id.new()),
    do: %{Message.user(text) | id: id, origin: %{kind: :user, id: nil}}

  defp assistant_msg(text),
    do: %Message{
      id: Id.new(),
      role: :assistant,
      model: "test/ok",
      stop_reason: :end_turn,
      content: [%Message.Text{text: text}]
    }

  defp link(session_id, call_id), do: %{session_id: session_id, call_id: call_id}

  defp seed_session(store, cwd, model, text, opts \\ []) do
    {parent, opts} = Keyword.pop(opts, :parent)
    id = if parent, do: Id.child(parent.session_id, parent.call_id), else: Id.new()
    {:ok, handle} = Store.create_session(store, id, cwd, model, parent, opts)
    {id, SessionFile.append_message(handle, Message.user(text), opts)}
  end

  defp query!(dir, sql, args \\ []) do
    {:ok, {:ok, rows}} =
      Store.with_db(dir, fn db ->
        {:ok, stmt} = Sqlite3.prepare(db, sql)

        try do
          if args != [], do: :ok = Sqlite3.bind(stmt, args)
          Sqlite3.fetch_all(db, stmt)
        after
          :ok = Sqlite3.release(db, stmt)
        end
      end)

    rows
  end

  defp fts_count(dir, ids) do
    ids = List.wrap(ids)
    holders = Enum.map_join(1..length(ids), ", ", &"?#{&1}")
    sql = "SELECT count(*) FROM session_search WHERE session_id IN (#{holders})"
    [[count]] = query!(dir, sql, ids)
    count
  end

  defp system_prompt_count(store, id) do
    {:ok, entries} = Store.list_entries(store, session_id: id)
    Enum.count(entries, &(&1.type == "system_prompt"))
  end

  defp assert_private_db!(dir, label) do
    db_file = Store.db_path(dir)
    assert Bitwise.band(File.stat!(db_file).mode, 0o777) == 0o600, "#{label}: db mode"

    for suffix <- ["-wal", "-shm"], sidecar = db_file <> suffix, File.exists?(sidecar) do
      assert Bitwise.band(File.stat!(sidecar).mode, 0o777) == 0o600, "#{label}: #{suffix} mode"
    end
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

  describe "WAL setup, migrations, and permissions" do
    test "opens in WAL mode at v5 and rejects unknown schema versions", %{dir: dir, tmp_dir: tmp} do
      assert File.regular?(Store.db_path(dir))
      assert query!(dir, "PRAGMA journal_mode") == [["wal"]]
      assert query!(dir, "PRAGMA user_version") == [[5]]

      other = Path.join(tmp, "future")
      seed = start_supervised!({Store, dir: other}, id: :future_seed)
      :ok = Store.execute(seed, "PRAGMA user_version = 99;")
      stop_supervised!(:future_seed)
      Process.flag(:trap_exit, true)
      assert {:error, {:unknown_version, 99}} = Store.start_link(dir: other)
    end

    test "migrates v1 through v2 to v3 (FTS backfill and message id dedup)", %{
      store: store,
      dir: dir
    } do
      {v1_id, _} = seed_session(store, "/repo", "test/ok", "before the migration")
      {id, dup_id} = {Id.new(), Id.new()}
      second = user_msg("later duplicate", dup_id)
      distinct = user_msg("distinct message")

      {:ok, h} = Store.create_session(store, id, "/repo", "test/ok")
      {:ok, h} = Store.append_message(h, user_msg("earliest copy", dup_id))
      {:ok, _} = Store.append_message(h, distinct)

      :ok =
        Store.execute(
          store,
          "DROP INDEX idx_session_entries_session_msg_id;" <>
            " DROP TRIGGER session_search_insert; DROP TRIGGER session_search_delete;" <>
            " DROP TABLE session_search; ALTER TABLE sessions DROP COLUMN limits;" <>
            " PRAGMA user_version = 1;"
        )

      payload = JSON.encode!(Store.Codec.encode(second))
      :ok = Store.execute(store, @insert_msg_sql, [id, "2026-12-08T12:00:00Z", payload])
      stop_supervised!(Store)

      store = start_supervised!({Store, dir: dir})
      assert query!(dir, "PRAGMA user_version") == [[5]]
      assert {:ok, [%{session_id: ^v1_id}]} = Store.search(store, "migration")
      assert {:ok, resumed} = Store.load_session(store, id, "/repo")

      # Migrated v5 store accepts NULL cwd sessions while preserving foreign-key cascade.
      {null_id, null_h} = seed_session(store, nil, "test/ok", "cwdless after migration")
      assert {:ok, %{cwd: nil}} = Store.find(store, null_id)
      assert {:ok, ^null_id, nil} = Store.pick(store, nil)
      assert {:ok, ^null_id, nil} = Store.pick(store, :any, id: null_id)
      assert {:error, :not_found} = Store.pick(store, "/repo", id: null_id)
      assert {:ok, [%{session_id: ^null_id, cwd: nil}]} = Store.search(store, "cwdless")
      assert {:ok, md} = Store.export_markdown(store, null_id)
      refute md =~ "**Directory:**"
      assert {:ok, jsonl} = Store.export_jsonl(store, null_id)
      assert jsonl =~ ~s("cwd":null)
      _ = null_h
      :ok = Store.execute(store, "DELETE FROM sessions WHERE id = ?1", [null_id])
      assert {:ok, []} = Store.list_entries(store, session_id: null_id)

      assert Enum.map(resumed.messages, &{&1.id, Message.text(&1)}) == [
               {dup_id, "earliest copy"},
               {distinct.id, "distinct message"}
             ]

      assert {:ok, []} = Store.search(store, "duplicate")
      assert {:ok, [%{session_id: ^id}]} = Store.search(store, "earliest")
      assert fts_count(dir, id) == 2
      {:ok, _} = Store.append_message(resumed.handle, second)
      assert {:ok, [_, _]} = Store.list_entries(store, session_id: id)

      # Corrupt limits and oversized (>310-digit) entry integers fail closed on load_session.
      :ok = Store.execute(store, "UPDATE sessions SET limits = ?1 WHERE id = ?2", ["{bad", id])
      assert {:error, {:invalid_entry, _}} = Store.load_session(store, id, "/repo")

      {big_int_id, _} = seed_session(store, "/repo", "test/ok", "seed")
      {:ok, [entry]} = Store.list_entries(store, session_id: big_int_id)
      base_json = JSON.encode!(entry.payload)

      # Preserve all valid message fields: 310-digit extra integer loads; 311-digit fails decode.
      with_int = fn digits ->
        String.replace_suffix(base_json, "}", ~s(,"n":#{String.duplicate("9", digits)}}))
      end

      :ok =
        Store.execute(
          store,
          "UPDATE session_entries SET payload = ?1 WHERE session_id = ?2",
          [with_int.(310), big_int_id]
        )

      assert {:ok, _} = Store.load_session(store, big_int_id, "/repo")

      :ok =
        Store.execute(
          store,
          "UPDATE session_entries SET payload = ?1 WHERE session_id = ?2",
          [with_int.(311), big_int_id]
        )

      assert {:error, {:invalid_entry, "entry payload is not a JSON object"}} =
               Store.load_session(store, big_int_id, "/repo")

      # Store.pick/2 with :any selects the newest session across all folders (not literal "any").
      {newest_id, _} = seed_session(store, "/other", "test/ok", "newest across folders")
      assert {:ok, ^newest_id, "/other"} = Store.pick(store, :any)

      # A v4 database with an orphan session_entry rolls back v4->v5 and keeps user_version at 4.
      bad_dir = Path.join(dir, "fk_fail")
      File.mkdir_p!(bad_dir)
      bad_db_path = Store.db_path(bad_dir)
      {:ok, bad_db} = Sqlite3.open(bad_db_path)

      :ok =
        Sqlite3.execute(bad_db, """
        PRAGMA foreign_keys = OFF;
        CREATE TABLE sessions (
          id TEXT PRIMARY KEY, cwd TEXT NOT NULL, model TEXT NOT NULL,
          parent_session_id TEXT, parent_call_id TEXT,
          created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
          prompt TEXT NOT NULL DEFAULT '', limits TEXT
        );
        CREATE TABLE session_entries (
          seq INTEGER PRIMARY KEY AUTOINCREMENT,
          session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
          type TEXT NOT NULL, timestamp TEXT NOT NULL, payload TEXT NOT NULL
        );
        INSERT INTO session_entries (session_id, type, timestamp, payload)
        VALUES ('orphan000001', 'message', '2026-01-01T00:00:00Z', '{}');
        PRAGMA user_version = 4;
        """)

      :ok = Sqlite3.close(bad_db)

      for _ <- 1..2 do
        assert {:error, {:foreign_key_check_failed, _}} =
                 Helyx.Store.Sqlite.open_and_prepare(bad_db_path)
      end
    end

    test "enforces 0600 permissions on db/sidecars and rejects symlinks", %{tmp_dir: tmp} do
      loose_dir = Path.join(tmp, "loose_sessions")
      File.mkdir!(loose_dir)
      File.chmod!(loose_dir, 0o755)
      store = start_supervised!({Store, dir: loose_dir}, id: :loose_first)
      {:ok, _} = Store.create_session(store, Id.new(), "/repo", "test/ok")
      assert_private_db!(loose_dir, "create")
      stop_supervised!(:loose_first)

      db_file = Store.db_path(loose_dir)
      File.chmod!(db_file, 0o644)
      File.write!(db_file <> "-wal", "")
      File.chmod!(db_file <> "-wal", 0o644)
      _reopened = start_supervised!({Store, dir: loose_dir}, id: :loose_second)
      assert_private_db!(loose_dir, "reopen")

      Process.flag(:trap_exit, true)
      target = Path.join(tmp, "target.txt")
      File.write!(target, "keep")
      File.chmod!(target, 0o644)

      for {label, suffix} <- [{"db", ""}, {"journal", "-journal"}] do
        sub = Path.join(tmp, "#{label}_sym")
        File.mkdir!(sub)
        File.ln_s!(target, Store.db_path(sub) <> suffix)
        assert Store.start_link(dir: sub) == {:error, :not_regular}, label
        assert Bitwise.band(File.stat!(target).mode, 0o777) == 0o644, "#{label}: target mode"
        if suffix != "", do: refute(File.exists?(Store.db_path(sub)), "#{label}: db created")
      end
    end
  end

  describe "sessions, entries, and load_session" do
    test "creates sessions, round-trips all entry types, and deduplicates system_prompt", %{
      store: store
    } do
      id = Id.new()
      assert {:ok, %Store{session_id: ^id} = h0} = Store.create_session(store, id, "/repo", "t/1")

      assert {:error, {:create_failed, :eexist}} =
               Store.create_session(store, id, "/other", "t/1")

      assert {:ok, %{id: ^id, cwd: "/repo", model: "t/1", parent: nil}} = Store.find(store, id)

      parent = link(id, "call_1")
      child_id = Id.child(id, "call_1")
      assert {:ok, _} = Store.create_session(store, child_id, "/repo", "t/1", parent)
      assert {:ok, %{parent: ^parent}} = Store.find(store, child_id)

      u1 = user_msg("hello")
      call = %Message.ToolCall{id: "c1", name: "bash", arguments: %{"cmd" => "ls"}}

      a1 = %Message{
        id: Id.new(),
        role: :assistant,
        model: "t/1",
        stop_reason: :tool_use,
        content: [%Message.Thinking{thinking: "hmm"}, %Message.Text{text: "running"}, call],
        usage: %Helyx.Usage{input: 10, output: 5}
      }

      tr = %{Message.tool_result(call, {:ok, "done"}) | id: Id.new()}
      u2 = user_msg("next")
      summary = %Summary{text: "recap", first_kept_id: u2.id, tokens_before: 800}

      {:ok, _} =
        with {:ok, h} <- Store.append_message(h0, u1),
             {:ok, h} <- Store.append_system_prompt(h, "sys v1"),
             {:ok, h} <- Store.append_system_prompt(h, "sys v1"),
             {:ok, h} <- Store.append_message(h, a1),
             {:ok, h} <- Store.append_message(h, tr),
             {:ok, h} <- Store.append_model_change(h, "t/2"),
             {:ok, h} <- Store.append_tools_change(h, ["bash", "read"]),
             {:ok, h} <- Store.append_resume_id(h, "claude-code", "res_1"),
             {:ok, h} <- Store.append_compaction(h, "claude-code", :auto, 500, 120, tr.id),
             {:ok, h} <- Store.append_message(h, u2),
             do: Store.append_summary(h, summary, u2.id)

      assert system_prompt_count(store, id) == 1
      assert {:ok, resumed} = Store.load_session(store, id, "/repo")
      assert {resumed.id, resumed.cwd, resumed.model} == {id, "/repo", "t/2"}
      assert Enum.map(resumed.messages, & &1.id) == [u1.id, a1.id, tr.id, u2.id]
      assert resumed.activated == ["bash", "read"]
      assert resumed.resume_ids == %{"claude-code" => {"res_1", 1, 1}}
      assert {resumed.summary, resumed.compacted} == {summary, {u2.id, nil}}
      assert {:error, :not_found} = Store.load_session(store, id, "/other")
      assert {:error, :invalid_id} = Store.load_session(store, "../bad")

      for {prompt, count} <- [{"sys v1", 1}, {"sys v2", 2}, {"sys v2", 2}, {nil, 3}, {nil, 3}] do
        {:ok, reloaded} = Store.load_session(store, id, "/repo")
        {:ok, _} = Store.append_system_prompt(reloaded.handle, prompt)
        assert system_prompt_count(store, id) == count, "prompt=#{inspect(prompt)}"
      end
    end

    test "append_message is idempotent on duplicate ids and fails on deleted sessions", %{
      store: store,
      dir: dir
    } do
      id = Id.new()
      {:ok, handle} = Store.create_session(store, id, "/repo", "test/ok", nil, now: 1_000)
      msg = user_msg("idempotent needle")
      {:ok, handle} = Store.append_message(handle, msg, now: 1_500)
      {:ok, _} = Store.append_message(handle, msg, now: 9_999)

      assert {:ok, [%{type: "message"}]} = Store.list_entries(store, session_id: id)
      assert {:ok, %{updated_at: 1_500}} = Store.find(store, id)
      assert {:ok, %{messages: [^msg]}} = Store.load_session(store, id, "/repo")
      assert fts_count(dir, id) == 1
      assert :ok = Store.delete_session(store, id)
      assert {:error, :not_found} = Store.append_message(handle, %{msg | id: Id.new()})
    end

    test "rejects corrupt entries and isolates unencodable caller payloads", %{store: store} do
      id = Id.new()
      {:ok, handle} = Store.create_session(store, id, "/repo", "test/ok")

      assert_raise Protocol.UndefinedError, fn ->
        Store.append_entry(store, id, "hook", %{"bad" => self()})
      end

      assert Process.alive?(store)
      SessionFile.append_message(handle, Message.user("still writable"))
      assert {:ok, %{messages: [_]}} = Store.load_session(store, id)

      bogus_id = Id.new()
      {:ok, _} = Store.create_session(store, bogus_id, "/repo", "test/ok")
      :ok = Store.append_entry(store, bogus_id, "bogus", %{"type" => "bogus"})
      assert {:error, {:invalid_entry, reason}} = Store.load_session(store, bogus_id)
      assert reason =~ "never produces"

      dup_sid = Id.new()
      {:ok, _} = Store.create_session(store, dup_sid, "/repo", "test/ok")
      payload = JSON.encode!(Store.Codec.encode(user_msg("dup")))
      :ok = Store.execute(store, "DROP INDEX idx_session_entries_session_msg_id")
      :ok = Store.execute(store, @insert_msg_sql, [dup_sid, "2026-12-08T11:00:00Z", payload])
      :ok = Store.execute(store, @insert_msg_sql, [dup_sid, "2026-12-08T11:00:01Z", payload])
      assert {:error, {:invalid_entry, dup_reason}} = Store.load_session(store, dup_sid)
      assert dup_reason =~ "repeats the id"
    end
  end

  describe "pick, list_saved, export, and search" do
    test "skips empty and child sessions, paginates stably by (updated_at, id)", %{store: store} do
      empty = Id.new()
      {:ok, _} = Store.create_session(store, empty, "/repo", "test/ok", nil, now: 9_999)
      child_opts = [parent: link(empty, "c1"), now: 9_999]
      {child, _} = seed_session(store, "/repo", "test/ok", "child prompt", child_opts)
      {s1, _} = seed_session(store, "/repo", "test/a", "first", now: 1_000)
      {s2, _} = seed_session(store, "/other", "test/b", "second", now: 2_000)
      {s3, h3} = seed_session(store, "/repo", "test/c", "third", now: 3_000)
      {:ok, _} = Store.append_model_change(h3, "test/c2")

      assert {:ok, ^s3, "/repo"} = Store.pick(store, "/repo")
      assert {:ok, ^child, "/repo"} = Store.pick(store, :any, id: child)

      assert {:ok, [%SessionSummary{id: ^s3, model: "test/c2", prompt: "third"}, %{id: ^s2}],
              next} = Store.list_saved(store, :all, 2)

      [mtime_str, cursor_id] = String.split(next, ":")
      cursor = {String.to_integer(mtime_str), cursor_id}

      assert {:ok, [%SessionSummary{id: ^s1, prompt: "first"}], nil} =
               Store.list_saved(store, :all, 2, cursor)

      assert {:ok, [%{id: ^s3}, %{id: ^s1}], nil} = Store.list_saved(store, "/repo", 10)
    end

    test "exports a session to valid JSONL and Markdown", %{store: store} do
      {id, handle} = seed_session(store, "/repo", "test/ok", "hello world")
      {:ok, _} = Store.append_message(handle, assistant_msg("hi there"))

      assert {:ok, jsonl} = Store.export_jsonl(store, id)
      lines = jsonl |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)

      assert Enum.map(lines, &{&1["type"], &1["role"]}) == [
               {"session", nil},
               {"message", "user"},
               {"message", "assistant"}
             ]

      assert %{"version" => 1, "id" => ^id, "cwd" => "/repo", "model" => "test/ok"} = hd(lines)
      assert {:ok, md} = Store.export_markdown(store, id)

      for expected <- ["# Session #{id}", "## User", "hello world", "## Assistant", "hi there"] do
        assert md =~ expected, "markdown missing #{inspect(expected)}"
      end

      assert {:error, :not_found} = Store.export_jsonl(store, Id.new())
      assert {:error, :not_found} = Store.export_markdown(store, Id.new())
    end

    test "searches message words, respects scopes, and rejects invalid args", %{store: store} do
      {s1, h1} = seed_session(store, "/repo", "test/a", "fix flaky websocket test", now: 1_000)
      {:ok, _} = Store.append_message(h1, assistant_msg("the websocket reconnects too early"))
      {s2, _} = seed_session(store, "/other", "test/b", "rename websocket module", now: 2_000)

      {:ok, h3} = Store.create_session(store, Id.new(), "/repo", "test/c")
      call = %Message.ToolCall{id: "c1", name: "bash", arguments: %{}}
      tool_msg = %{Message.tool_result(call, {:ok, "websocket"}) | id: Id.new()}
      {:ok, h3} = Store.append_message(h3, tool_msg)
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

      for {label, query, opts, expected} <- [
            {"blank query", "  ", [], :invalid_query},
            {"oversized query", String.duplicate("a", 1_001), [], :invalid_query},
            {"zero limit", "x", [limit: 0], :invalid_limit},
            {"over-max limit", "x", [limit: 101], :invalid_limit}
          ] do
        assert Store.search(store, query, opts) == {:error, expected}, label
      end
    end
  end

  describe "concurrent WAL reads" do
    test "with_db reads concurrently while store writes", %{store: store, dir: dir} do
      {id, handle} = seed_session(store, "/repo", "test/ok", "seed")

      writer =
        Task.async(fn ->
          for i <- 1..20, do: SessionFile.append_message(handle, Message.user("msg #{i}"))
        end)

      readers =
        for _ <- 1..4 do
          Task.async(fn ->
            for _ <- 1..10 do
              assert {:ok, {:ok, sessions}} = Store.with_db(dir, &Store.list_sessions/1)
              assert Enum.any?(sessions, &(&1.id == id))
            end
          end)
        end

      Task.await_many([writer | readers], 10_000)
      assert {:ok, entries} = Store.list_entries(store, session_id: id)
      assert length(entries) == 21
    end

    test "list_saved, load_session, and search do not block behind a busy Store writer", %{
      store: store
    } do
      {id, _} = seed_session(store, "/repo", "test/ok", "nonblocking wal query")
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
         %{store: store} do
      ids =
        for i <- 1..15 do
          {id, handle} = seed_session(store, "/repo", "test/ok", "msg #{i}a")
          SessionFile.append_message(handle, Message.user("msg #{i}b"))
          id
        end

      deleter = Task.async(fn -> Enum.each(ids, &Store.delete_session(store, &1)) end)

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
      {id, _} = seed_session(mem, "/repo", "test/ok", "memory fallback query")
      assert {:ok, %{id: ^id}} = Store.find(mem, id)
      assert {:ok, [%SessionSummary{id: ^id}], nil} = Store.list_saved(mem, :all, 10)
      assert {:ok, %{id: ^id, messages: [_]}} = Store.load_session(mem, id, "/repo")
      assert {:ok, [%{session_id: ^id}]} = Store.search(mem, "fallback")
    end
  end

  describe "retention" do
    test "delete_session cascades descendants, cleans FTS, keeps others, and validates ids", %{
      store: store,
      dir: dir
    } do
      {p_id, _} = seed_session(store, "/repo", "test/ok", "parent cascade needle")
      {c_id, _} = seed_session(store, "/repo", "test/ok", "child", parent: link(p_id, "c1"))
      {gc_id, _} = seed_session(store, "/repo", "test/ok", "grand", parent: link(c_id, "c2"))
      {keeper_id, _} = seed_session(store, "/repo", "test/ok", "keeper needle")

      missing_parent = Id.new()
      orphan_id = Id.child(missing_parent, "call_1")
      orphan_link = link(missing_parent, "call_1")
      {:ok, _} = Store.create_session(store, orphan_id, "/repo", "test/ok", orphan_link)

      assert {:ok, [%{session_id: ^p_id}]} = Store.search(store, "parent")
      assert :ok = Store.delete_session(store, p_id)
      tree = [p_id, c_id, gc_id]

      for id <- tree do
        assert Store.find(store, id) == {:error, :not_found}, "deleted #{id}"
        assert Store.list_entries(store, session_id: id) == {:ok, []}, "entries #{id}"
      end

      assert {:ok, []} = Store.search(store, "parent")
      assert fts_count(dir, tree) == 0
      assert {:ok, %{id: ^keeper_id}} = Store.find(store, keeper_id)
      assert {:ok, [%{session_id: ^keeper_id}]} = Store.search(store, "keeper")

      for {label, id, expected} <- [
            {"already deleted", p_id, :not_found},
            {"invalid id", "../bad", :invalid_id},
            {"missing parent", missing_parent, :not_found}
          ] do
        assert Store.delete_session(store, id) == {:error, expected}, label
      end

      assert {:ok, _} = Store.find(store, orphan_id)
    end
  end
end
