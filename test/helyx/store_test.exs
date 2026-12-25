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

  describe "WAL setup, schema invariants, and permissions" do
    test "opens in WAL mode with _helyx_meta v2 and rejects unknown or foreign databases", %{
      dir: dir,
      tmp_dir: tmp
    } do
      assert File.regular?(Store.db_path(dir))
      assert query!(dir, "PRAGMA journal_mode") == [["wal"]]

      assert query!(dir, "SELECT version FROM _helyx_meta WHERE component = 'core'") == [[2]]

      other = Path.join(tmp, "future")
      seed = start_supervised!({Store, dir: other}, id: :future_seed)
      :ok = Store.execute(seed, "UPDATE _helyx_meta SET version = 99 WHERE component = 'core';")
      stop_supervised!(:future_seed)
      Process.flag(:trap_exit, true)
      assert {:error, {:unknown_version, 99}} = Store.start_link(dir: other)

      foreign = Path.join(tmp, "foreign")
      File.mkdir!(foreign)
      {:ok, raw} = Sqlite3.open(Store.db_path(foreign))
      :ok = Sqlite3.execute(raw, "CREATE TABLE other (x INTEGER);")
      :ok = Sqlite3.close(raw)
      assert {:error, {:unknown_version, 0}} = Store.start_link(dir: foreign)

      # Legacy PRAGMA user_version database without `_helyx_meta` is refused.
      legacy = Path.join(tmp, "legacy_v1")
      File.mkdir!(legacy)
      {:ok, lraw} = Sqlite3.open(Store.db_path(legacy))
      :ok = Sqlite3.execute(lraw, "CREATE TABLE sessions (id TEXT); PRAGMA user_version = 1;")
      :ok = Sqlite3.close(lraw)
      assert {:error, {:unknown_version, 1}} = Store.start_link(dir: legacy)

      # Malformed non-STRICT `_helyx_meta` (even with duplicate rows) fails cleanly.
      bad_meta = Path.join(tmp, "bad_meta")
      File.mkdir!(bad_meta)
      {:ok, mraw} = Sqlite3.open(Store.db_path(bad_meta))

      :ok =
        Sqlite3.execute(
          mraw,
          "CREATE TABLE _helyx_meta (component, version); " <>
            "INSERT INTO _helyx_meta VALUES ('core', 1), ('core', 1);"
        )

      :ok = Sqlite3.close(mraw)
      assert {:error, {:unknown_version, 0}} = Store.start_link(dir: bad_meta)

      # Incomplete Core schema (missing required table) is refused.
      incomplete = Path.join(tmp, "incomplete")
      inc_seed = start_supervised!({Store, dir: incomplete}, id: :inc_seed)
      :ok = Store.execute(inc_seed, "DROP TABLE session_entries;")
      stop_supervised!(:inc_seed)
      assert {:error, {:unknown_version, 2}} = Store.start_link(dir: incomplete)

      # Read-only or non-0600 valid DB is normalized to 0600 and immediately writable.
      for {label, perm} <- [
            {"readonly_0444", 0o444},
            {"readonly_0400", 0o400},
            {"exec_0700", 0o700}
          ] do
        ro = Path.join(tmp, label)
        _ = start_supervised!({Store, dir: ro}, id: :"seed_#{label}")
        stop_supervised!(:"seed_#{label}")
        db_file = Store.db_path(ro)
        File.chmod!(db_file, perm)
        reopened = start_supervised!({Store, dir: ro}, id: :"open_#{label}")
        assert Bitwise.band(File.stat!(db_file).mode, 0o777) == 0o600, label
        assert {:ok, _} = Store.create_session(reopened, Id.new(), ro, "test/ok")
        stop_supervised!(:"open_#{label}")
      end

      # Coexisting component in `_helyx_meta` (e.g. Hub) lets Core initialize cleanly.
      shared = Path.join(tmp, "shared_meta")
      File.mkdir!(shared)
      {:ok, sraw} = Sqlite3.open(Store.db_path(shared))

      :ok =
        Sqlite3.execute(
          sraw,
          "CREATE TABLE _helyx_meta (component TEXT PRIMARY KEY, version INTEGER NOT NULL) STRICT;" <>
            "CREATE TABLE users (id TEXT PRIMARY KEY) STRICT;" <>
            "INSERT INTO _helyx_meta (component, version) VALUES ('hub', 1);"
        )

      :ok = Sqlite3.close(sraw)
      shared_store = start_supervised!({Store, dir: shared}, id: :shared_meta)
      assert {:ok, []} = Helyx.DB.all(shared_store, "SELECT id FROM sessions")

      assert query!(shared, "SELECT component, version FROM _helyx_meta ORDER BY component") ==
               [["core", 2], ["hub", 1]]

      stop_supervised!(:shared_meta)

      # Concurrent opens on a brand-new database path all succeed atomically.
      conc = Path.join(tmp, "concurrent.db")

      results =
        1..8
        |> Enum.map(fn _ -> Task.async(fn -> Helyx.Store.Sqlite.open_and_prepare(conc) end) end)
        |> Task.await_many(10_000)

      assert Enum.all?(results, &match?({:ok, _, _}, &1)), inspect(results)
      for {:ok, db, stmts} <- results, do: :ok = Helyx.Store.Sqlite.release_and_close(db, stmts)
    end

    test "supports NULL cwd, idempotent message IDs, FTS, and fail-closed tools/integers", %{
      store: store,
      dir: dir
    } do
      {id, dup_id} = {Id.new(), Id.new()}
      first = user_msg("earliest copy", dup_id)
      duplicate = user_msg("later duplicate", dup_id)
      distinct = user_msg("distinct message")

      {:ok, h} = Store.create_session(store, id, "/repo", "test/ok")
      {:ok, h} = Store.append_message(h, first)
      {:ok, h} = Store.append_message(h, duplicate)
      {:ok, _} = Store.append_message(h, distinct)
      assert {:ok, resumed} = Store.load_session(store, id, "/repo")

      assert Enum.map(resumed.messages, &{&1.id, Message.text(&1)}) == [
               {dup_id, "earliest copy"},
               {distinct.id, "distinct message"}
             ]

      assert {:ok, []} = Store.search(store, "duplicate")
      assert {:ok, [%{session_id: ^id}]} = Store.search(store, "earliest")
      assert fts_count(dir, id) == 2

      # Store accepts NULL cwd sessions while preserving foreign-key cascade and exports.
      {null_id, _null_h} = seed_session(store, nil, "test/ok", "cwdless session")
      assert {:ok, %{cwd: nil}} = Store.find(store, null_id)
      assert {:ok, ^null_id, nil} = Store.pick(store, nil)
      assert {:ok, ^null_id, nil} = Store.pick(store, :any, id: null_id)
      assert {:error, :not_found} = Store.pick(store, "/repo", id: null_id)
      assert {:ok, [%{session_id: ^null_id, cwd: nil}]} = Store.search(store, "cwdless")
      assert {:ok, md} = Store.export_markdown(store, null_id)
      refute md =~ "**Directory:**"
      :ok = Store.execute(store, "DELETE FROM sessions WHERE id = ?1", [null_id])
      assert {:ok, []} = Store.list_entries(store, session_id: null_id)

      # Corrupt tools and oversized (>310-digit) entry integers fail closed on load_session.
      :ok = Store.execute(store, "UPDATE sessions SET tools = ?1 WHERE id = ?2", ["{bad", id])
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

      :ok =
        Store.execute(
          store,
          "UPDATE sessions SET updated_at = updated_at + 10 WHERE id = ?1",
          [newest_id]
        )

      assert {:ok, ^newest_id, "/other"} = Store.pick(store, :any)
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
      assert :ok = Store.execute(store, "DELETE FROM sessions WHERE id = ?1", [id])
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

    test "exports a session to Markdown", %{store: store} do
      {id, handle} = seed_session(store, "/repo", "test/ok", "hello world")
      {:ok, _} = Store.append_message(handle, assistant_msg("hi there"))

      assert {:ok, md} = Store.export_markdown(store, id)

      for expected <- ["# Session #{id}", "## User", "hello world", "## Assistant", "hi there"] do
        assert md =~ expected, "markdown missing #{inspect(expected)}"
      end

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
              assert {:ok, {:ok, rows}} =
                       Store.with_db(dir, &Helyx.DB.all(&1, "SELECT id FROM sessions"))

              assert Enum.any?(rows, &(&1 == [id]))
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

      deleter =
        Task.async(fn ->
          Enum.each(ids, &Store.execute(store, "DELETE FROM sessions WHERE id = ?1", [&1]))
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

    test "Helyx.DB.transaction isolates callback raises, honors deadlines, and manages component schema",
         %{store: store} do
      alias Helyx.DB

      assert :ok =
               DB.ensure_schema(
                 store,
                 "ext",
                 ["ext_items"],
                 1,
                 """
                 CREATE TABLE ext_items (id TEXT PRIMARY KEY) STRICT;
                 INSERT INTO _helyx_meta (component, version) VALUES ('ext', 1);
                 """
               )

      assert :ok = DB.ensure_schema(store, "ext", ["ext_items"], 1, "INVALID SQL")

      assert {:error, {:version, 1}} =
               DB.ensure_schema(store, "ext", ["ext_items"], 2, "INVALID SQL")

      # Exception inside writer transaction rolls back and keeps Store alive.
      assert_raise RuntimeError, "boom", fn ->
        DB.transaction(store, fn conn ->
          :ok = DB.run(conn, "INSERT INTO ext_items (id) VALUES (?1)", ["rolled_back"])
          raise "boom"
        end)
      end

      assert Process.alive?(store)
      assert {:ok, []} = DB.all(store, "SELECT id FROM ext_items")

      # Deadline elapsed before commit rolls back without writing.
      past = System.monotonic_time(:millisecond)
      assert {:error, :timeout} = DB.transaction(store, fn _ -> :ok end, deadline: past)

      soon = System.monotonic_time(:millisecond) + 30

      assert {:error, :timeout} =
               DB.transaction(
                 store,
                 fn conn ->
                   :ok = DB.run(conn, "INSERT INTO ext_items (id) VALUES (?1)", ["late"])
                   Process.sleep(50)
                   :ok
                 end,
                 deadline: soon
               )

      assert {:ok, []} = DB.all(store, "SELECT id FROM ext_items")

      # Non-ok / wider tuples roll back instead of committing.
      assert {:ok, :partial, :error} =
               DB.transaction(store, fn conn ->
                 :ok = DB.run(conn, "INSERT INTO ext_items (id) VALUES (?1)", ["wide_tuple"])
                 {:ok, :partial, :error}
               end)

      assert {:ok, []} = DB.all(store, "SELECT id FROM ext_items")

      # Normal write commits and is visible via concurrent DB.read.
      assert :ok =
               DB.transaction(store, fn conn ->
                 DB.run(conn, "INSERT INTO ext_items (id) VALUES (?1)", ["kept"])
               end)

      assert {:ok, [["kept"]]} = DB.all(store, "SELECT id FROM ext_items")

      # Unavailable store returns :failed (never :not_found or exit) so callers retry safely.
      {id, _} = seed_session(store, "/repo", "test/ok", "survives outage")
      missing_store = :"stopped_store_#{System.unique_integer([:positive])}"
      assert {:error, :failed} = Store.pick(missing_store, :any, id: id)
      assert {:error, :failed} = Store.load_session(missing_store, id)
      assert {:error, :failed} = DB.transaction(missing_store, fn _ -> :ok end)
    end
  end
end
