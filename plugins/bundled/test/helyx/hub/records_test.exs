defmodule Helyx.Hub.RecordsTest do
  use ExUnit.Case, async: true

  alias Helyx.Hub
  alias Helyx.Provider.Fake
  alias Helyx.Test.Events
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir

  @server_token "the server token"
  @missing "AAAAAAAAAAAA"

  setup %{tmp_dir: dir} = context do
    core = :"core_#{System.unique_integer([:positive])}"
    core_opts = [name: core, plugins: [Fake, Helyx.Test.Tool.Block]]

    core_opts =
      if context[:no_data] do
        core_opts
      else
        data = Path.join(dir, "data")
        File.mkdir_p!(data)
        File.chmod!(data, 0o700)
        Keyword.put(core_opts, :sessions_dir, data)
      end

    start_supervised!({Helyx.Core, core_opts}, id: :core)

    hub_opts =
      [core: core, default_owner: "owner", server_token: fn -> @server_token end] ++
        if(context[:store], do: [store: context.store], else: [])

    hub = start_supervised!(Supervisor.child_spec({Hub, hub_opts}, id: :hub))
    transport = start_supervised!({WebSocket, core: core, port: 0, authority: Hub.authority(hub)})
    %{hub: hub, port: WebSocket.port(transport), core: core}
  end

  defp open(port, token \\ nil) do
    {:ok, socket} = Client.upgrade(port)
    nonce = Client.challenge(socket)

    hello =
      if token,
        do: Map.put(Client.hello(nonce, token), "token", hd(String.split(token, "."))),
        else: Client.hello(nonce, @server_token)

    Client.send_frame(socket, hello)
    {:frame, %{"type" => "welcome"}} = Client.recv(socket)
    socket
  end

  defp user(context, name) do
    {:ok, %{id: id}} = Hub.add_user(context.hub, name)
    {:ok, token} = Hub.create_token(context.hub, id, "laptop")
    {id, open(context.port, token)}
  end

  defp start(socket, model \\ "fake/echo") do
    params = %{"cwd" => File.cwd!(), "model" => model}
    %{"result" => %{"session" => id}} = Client.request(socket, "s", "start", params)
    id
  end

  defp req(socket, op, params), do: Client.request(socket, "r", op, params)
  defp update(s, id, fields), do: req(s, "hub.records.update", Map.put(fields, "session", id))
  defp organize(s, id, params), do: req(s, "session.organize", Map.put(params, "session", id))
  defp record(s, id), do: ok_record(req(s, "hub.records.get", %{"session" => id}))
  defp ok_record(%{"result" => %{"record" => rec}}), do: rec
  defp ok_project(%{"result" => %{"project" => project}}), do: project
  defp err_code(res), do: get_in(res, ["error", "code"])
  defp wait_rec(s, id, fun), do: Events.wait_until(fn -> fun.(record(s, id)) end)

  defp assert_missing_eq(socket, op, id, params \\ %{}) do
    key = if op == "resume", do: "id", else: "session"
    got = req(socket, op, Map.put(params, key, id))
    missing = req(socket, op, Map.put(params, key, @missing))
    assert got["error"] == missing["error"], "#{op} #{inspect(params)}"
    assert got["ok"] == false
  end

  defp assert_unknown_project(got, missing, label \\ "") do
    assert got["error"] == missing["error"], label
    assert err_code(got) == "unknown_project", label
  end

  defp page_all(search, cursor \\ nil) do
    params = if cursor, do: %{"limit" => 2, "after" => cursor}, else: %{"limit" => 2}
    %{"result" => %{"items" => items, "next" => next}} = search.(params)
    ids = Enum.map(items, & &1["session"])
    if next, do: [ids | page_all(search, next)], else: [ids]
  end

  defp sql(%{tmp_dir: dir}, query, params) do
    {:ok, db} = Exqlite.Sqlite3.open(Helyx.Store.db_path(Path.join(dir, "data")))
    {:ok, stmt} = Exqlite.Sqlite3.prepare(db, query)
    :ok = Exqlite.Sqlite3.bind(stmt, params)
    :done = Exqlite.Sqlite3.step(db, stmt)
    :ok = Exqlite.Sqlite3.release(db, stmt)
    :ok = Exqlite.Sqlite3.close(db)
  end

  # Fails row writes while reads still succeed, simulating busy/deadline write failures.
  defmodule NoRowWrite do
    @moduledoc false
    alias Helyx.Hub.Store.SQLite

    for {name, arity} <- SQLite.__info__(:functions),
        name not in [:seen_record, :ensure_records] do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: SQLite.unquote(name)(unquote_splicing(args))
    end

    def seen_record(_db, _record, _deadline), do: {:error, :busy}
    def ensure_records(_db, _records, _deadline), do: {:error, :busy}
  end

  describe "refused equals missing (decision 8, Boundaries)" do
    test "every operation on a private session of another user, running and stopped", context do
      {_, ann} = user(context, "ann")
      running = start(ann)
      stopped = start(ann)
      %{"ok" => true} = req(ann, "stop", %{"session" => stopped})
      owner = open(context.port)
      {_, bob} = user(context, "bob")
      big_answer = %{"a" => String.duplicate("b", Helyx.Session.max_answer_bytes())}
      long_origin = %{"kind" => "product", "id" => String.duplicate("o", 300)}

      cases = [
        {"subscribe", %{}},
        {"history", %{"instance_id" => "x", "before" => "y"}},
        {"prompt", %{"text" => "hi"}},
        {"prompt", %{"text" => "hi", "origin" => %{"kind" => "product", "id" => ""}}},
        {"prompt", %{"text" => "hi", "origin" => long_origin}},
        {"steer", %{"text" => "hi"}},
        {"follow_up", %{"text" => "hi"}},
        {"abort", %{}},
        {"set_model", %{"model" => "fake/echo"}},
        {"set_model", %{"model" => "not a model ref"}},
        {"compact", %{}},
        {"answer", %{"ask_id" => "a", "answer" => %{}}},
        {"answer", %{"ask_id" => "a", "answer" => big_answer}},
        {"stop", %{}},
        {"resume", %{}},
        {"hub.records.get", %{}},
        {"hub.records.update", %{"title" => "t"}},
        {"hub.records.delete", %{}}
      ]

      for socket <- [owner, bob], {op, params} <- cases, refused <- [running, stopped] do
        assert_missing_eq(socket, op, refused, params)
      end
    end
  end

  describe "hub.records" do
    test "get returns owner, fields, prompt updates, child parent link, and omits stored",
         context do
      {ann_id, ann} = user(context, "ann")
      session = start(ann)
      rec = record(ann, session)
      assert rec["session"] == session and rec["owner"] == %{"id" => ann_id, "name" => "ann"}
      assert %{"visibility" => "private", "labels" => [], "title" => ""} = rec

      owner = open(context.port)
      own = start(owner)
      assert %{"created_at" => at, "owner" => %{"name" => "owner"}} = record(owner, own)
      assert is_integer(at)
      assert %{"ok" => true} = req(owner, "prompt", %{"session" => own, "text" => "first words"})
      wait_rec(owner, own, &(&1["status"] == "idle" and &1["prompt"] == "first words"))

      own_rec = record(owner, own)
      assert %{"model" => "fake/echo", "prompt" => "first words", "status" => "idle"} = own_rec
      assert %{"parent" => nil} = own_rec
      assert own_rec["cwd"] == File.cwd!()
      assert is_integer(own_rec["active_at"])
      refute Map.has_key?(own_rec, "stored")

      # Child session parent link is recorded by the feed and repaired on get after delete.
      link = %{session_id: own, call_id: "call-1"}
      expected = %{"session" => own, "kind" => "child"}

      {:ok, child} =
        Helyx.Sessions.start(context.core, cwd: File.cwd!(), model: "fake/echo", parent: link)

      wait_rec(owner, child.id, &(&1["parent"] == expected))
      assert record(owner, child.id)["status"] == "idle"
      assert %{"ok" => true} = req(owner, "hub.records.delete", %{"session" => child.id})
      wait_rec(owner, child.id, &(&1["parent"] == expected))
    end

    test "status is running during a turn, idle after abort, and stopped after stop", context do
      name = :"status_#{context.core}"
      Process.register(self(), name)
      model = "status_#{System.unique_integer([:positive])}"
      call = %Helyx.Message.ToolCall{id: "c1", name: "block", arguments: %{"to" => "#{name}"}}
      :ok = Fake.script(context.core, model, [[call], ["done"]])

      owner = open(context.port)
      session = start(owner, "fake/#{model}")
      assert %{"ok" => true} = req(owner, "prompt", %{"session" => session, "text" => "go"})
      assert_receive {:blocked, _}
      wait_rec(owner, session, &(&1["status"] == "running"))

      for {op, expected} <- [{"abort", "idle"}, {"stop", "stopped"}] do
        assert %{"ok" => true} = req(owner, op, %{"session" => session})
        wait_rec(owner, session, &(&1["status"] == expected))
      end
    end

    test "update bounds, hub visibility ACL, projects, and delete handoff", context do
      {_, ann} = user(context, "ann")
      {_, bob} = user(context, "bob")
      session = start(ann)
      upd = &ok_record(update(ann, session, &1))

      for fields <- [
            %{},
            %{"title" => String.duplicate("t", 257)},
            %{"title" => String.duplicate("t", 255) <> "é"},
            %{"title" => "a\nb"},
            %{"title" => "a\u0085b"},
            %{"title" => "a\u007fb"},
            %{"labels" => Enum.map(1..17, &"l#{&1}")},
            %{"labels" => [String.duplicate("l", 65)]},
            %{"labels" => [String.duplicate("l", 63) <> "é"]},
            %{"labels" => [""]},
            %{"labels" => "release"},
            %{"visibility" => "public"},
            %{"archived" => "yes"},
            %{"project" => 7},
            %{"other" => 1}
          ] do
        assert err_code(update(ann, session, fields)) == "bad_params", inspect(fields)
      end

      assert upd.(%{"title" => ""})["title"] == ""
      assert %{"labels" => [long]} = upd.(%{"labels" => [String.duplicate("l", 62) <> "é"]})
      assert byte_size(long) == 64

      %{"id" => mine} = ok_project(req(ann, "hub.projects.create", %{"name" => "web"}))
      %{"id" => bobs} = ok_project(req(bob, "hub.projects.create", %{"name" => "web"}))

      updated =
        upd.(%{
          "title" => String.duplicate("t", 254) <> "é",
          "labels" => Enum.map(1..16, &"l#{&1}") ++ ["l1"],
          "visibility" => "hub",
          "archived" => true,
          "project" => mine
        })

      assert length(updated["labels"]) == 16 and byte_size(updated["title"]) == 256
      assert %{"visibility" => "hub", "archived" => true, "project" => ^mine} = updated

      # Hub reader sees record with project redacted, can subscribe, cannot mutate.
      assert %{"project" => nil} = record(bob, session)
      assert %{"ok" => true} = req(bob, "subscribe", %{"session" => session})

      for {op, params} <- [
            {"hub.records.update", %{"session" => session, "title" => "x"}},
            {"abort", %{"session" => session}},
            {"hub.records.delete", %{"session" => session}}
          ] do
        assert err_code(req(bob, op, params)) == "forbidden", op
      end

      other = update(ann, session, %{"project" => bobs})
      assert_unknown_project(other, update(ann, session, %{"project" => @missing}))
      assert %{"project" => nil} = upd.(%{"project" => nil})
      assert %{"project" => ^mine} = upd.(%{"project" => mine})
      assert %{"ok" => true} = req(ann, "hub.projects.delete", %{"project" => mine})
      assert %{"project" => nil} = record(ann, session)

      # Deleting a record hands the session back to the default owner, repaired on get.
      assert upd.(%{"title" => "mine"})["title"] == "mine"
      assert %{"ok" => true} = req(ann, "hub.records.delete", %{"session" => session})
      owner = open(context.port)
      assert %{"title" => "", "owner" => %{"name" => "owner"}} = record(owner, session)
      assert err_code(req(ann, "hub.records.get", %{"session" => session})) == "session_not_found"
    end

    @tag store: NoRowWrite
    test "get answers failed when store cannot write a found session row", context do
      owner = open(context.port)
      session = start(owner)
      assert err_code(req(owner, "hub.records.get", %{"session" => session})) == "failed"
    end
  end

  describe "session.organize" do
    test "actions, derived inbox, unread/mark_read, feed change, bounds, and access", context do
      owner = open(context.port)
      {_, bob} = user(context, "bob")
      session = start(owner)
      at = System.os_time(:second) + 3_600

      actions = [
        {%{"action" => "pin"},
         %{"pinned" => true, "inbox" => "active", "unread" => false, "last_read_seq" => 0}, nil},
        {%{"action" => "unpin"}, %{"pinned" => false}, nil},
        {%{"action" => "snooze", "snoozed_until" => at}, %{"snoozed_until" => at}, nil},
        {%{"action" => "unsnooze"}, %{"snoozed_until" => nil}, nil},
        {%{"action" => "settle"}, %{"inbox" => "settled"}, "settled_at"},
        {%{"action" => "archive"}, %{"archived" => true, "inbox" => "archived"}, "archived_at"},
        {%{"action" => "reopen"},
         %{"archived" => false, "archived_at" => nil, "settled_at" => nil, "inbox" => "active"},
         nil},
        {%{"action" => "mark_read", "seq" => 5}, %{"last_read_seq" => 5}, nil}
      ]

      for {params, expected, int_key} <- actions do
        rec = ok_record(organize(owner, session, params))
        assert Map.take(rec, Map.keys(expected)) == expected, inspect(params)
        assert is_nil(int_key) or is_integer(rec[int_key]), inspect(params)
      end

      for params <- [
            %{},
            %{"action" => "nope"},
            %{"action" => "snooze"},
            %{"action" => "snooze", "snoozed_until" => System.os_time(:second) - 10},
            %{"action" => "snooze", "snoozed_until" => at, "seq" => 1},
            %{"action" => "pin", "snoozed_until" => at},
            %{"action" => "pin", "seq" => 1},
            %{"action" => "mark_read", "seq" => -1},
            %{"action" => "mark_read", "snoozed_until" => at},
            %{"action" => "pin", "other" => 1}
          ] do
        assert err_code(organize(owner, session, params)) == "bad_params", inspect(params)
      end

      assert err_code(organize(bob, session, %{"action" => "pin"})) == "session_not_found"
      update(owner, session, %{"visibility" => "hub"})
      assert err_code(organize(bob, session, %{"action" => "pin"})) == "forbidden"
      assert err_code(organize(owner, @missing, %{"action" => "pin"})) == "session_not_found"

      # Turn end marks record unread until mark_read; organize changes emit on the live feed.
      feed = open(context.port)
      assert %{"ok" => true} = req(feed, "records.subscribe", %{})
      assert %{"ok" => true} = req(owner, "prompt", %{"session" => session, "text" => "hi"})
      wait_rec(owner, session, &(&1["unread"] and &1["status"] == "idle"))

      marked = ok_record(organize(owner, session, %{"action" => "mark_read"}))
      assert %{"unread" => false, "last_read_seq" => seq} = marked
      assert seq > 0
      assert %{"ok" => true} = organize(owner, session, %{"action" => "pin"})
      assert pinned_change(feed, session)

      # Non-default user can organize their own session too.
      {_, ann} = user(context, "ann")
      ann_session = start(ann)
      assert %{"pinned" => true} = ok_record(organize(ann, ann_session, %{"action" => "pin"}))
    end

    defp pinned_change(socket, session) do
      case Client.recv(socket) do
        {:frame, %{"type" => "record", "change" => %{"record" => rec}}} ->
          if rec["session"] == session and rec["pinned"] == true,
            do: true,
            else: pinned_change(socket, session)

        {tag, _other} when tag in [:frame, :ping] ->
          pinned_change(socket, session)
      end
    end
  end

  describe "the existence check" do
    test "live session survives missing row; invalid stored models match missing", context do
      owner = open(context.port)
      running = start(owner)
      now = System.os_time(:second)
      ins = "INSERT INTO sessions(id,cwd,model,created_at,updated_at) VALUES(?1,?2,?3,?4,?4)"

      for {id, model} <- [{"DAMAGEDxxxxx", ""}, {"CONTROLxxxxx", "fake/\u0007echo"}] do
        sql(context, ins, [id, File.cwd!(), model, now])
      end

      sql(context, "DELETE FROM sessions WHERE id = ?1", [running])
      assert record(owner, running)["session"] == running
      assert ok_record(update(owner, running, %{"title" => "t"}))["title"] == "t"

      assert_missing_eq(owner, "hub.records.update", "DAMAGEDxxxxx", %{"title" => "t"})
      assert_missing_eq(owner, "hub.records.get", "CONTROLxxxxx")
      assert {:ok, [_ | _]} = Hub.users(context.hub)
    end

    @tag :no_data
    test "Core with no data folder treats overlong cwd as missing", context do
      owner = open(context.port)
      params = %{"cwd" => "/" <> String.duplicate("a", 4_096), "model" => "fake/echo"}
      %{"result" => %{"session" => id}} = req(owner, "start", params)

      assert_missing_eq(owner, "hub.records.update", id, %{"title" => "t"})
      ok = start(owner)
      assert ok_record(update(owner, ok, %{"title" => "t"}))["title"] == "t"
      assert {:ok, _} = Hub.users(context.hub)
    end
  end

  describe "hub.records.search" do
    test "access, filters, paging, and param bounds", context do
      {_, ann} = user(context, "ann")
      {_, bob} = user(context, "bob")
      sessions = for _ <- 1..5, do: start(ann)
      [s1, s2, s3 | _] = sessions
      update(ann, s1, %{"title" => "Release Notes", "labels" => ["release"]})
      s2_f = %{"title" => "release plan", "labels" => ["release", "plan"], "visibility" => "hub"}
      update(ann, s2, s2_f)
      update(ann, s3, %{"archived" => true})
      bob_session = start(bob)
      update(bob, bob_session, %{"title" => "bob release", "visibility" => "hub"})

      ids = fn res -> Enum.map(res["result"]["items"], & &1["session"]) end
      search = &req(ann, "hub.records.search", &1)

      for {socket, params, expected} <- [
            {ann, %{"query" => "RELEASE"}, [s1, s2, bob_session]},
            {ann, %{"query" => "release", "mine" => true}, [s1, s2]},
            {ann, %{"labels" => ["release", "plan"]}, [s2]},
            {ann, %{"archived" => true}, [s3]},
            {bob, %{"query" => "release"}, [s2, bob_session]}
          ] do
        got = ids.(req(socket, "hub.records.search", params))
        assert Enum.sort(got) == Enum.sort(expected), inspect(params)
      end

      pages = page_all(search)
      assert pages |> List.flatten() |> Enum.sort() == Enum.sort(sessions ++ [bob_session])
      assert Enum.all?(pages, &(length(&1) <= 2))

      for {params, expected} <- [
            {%{"limit" => 0}, "bad_params"},
            {%{"limit" => 257}, "bad_params"},
            {%{"after" => "x"}, "bad_params"},
            {%{"after" => "1:short"}, "bad_params"},
            {%{"after" => "9223372036854775808:AAAAAAAAAAAA"}, "bad_params"},
            {%{"query" => String.duplicate("q", 257)}, "bad_params"},
            {%{"query" => String.duplicate("q", 255) <> "é"}, "bad_params"},
            {%{"mine" => "yes"}, "bad_params"},
            {%{"other" => 1}, "bad_params"},
            {%{"limit" => 256, "query" => String.duplicate("q", 256)}, nil},
            {%{"limit" => 1, "query" => String.duplicate("q", 254) <> "é"}, nil},
            {%{"after" => "9223372036854775807:AAAAAAAAAAAA"}, nil}
          ] do
        res = search.(params)
        assert {res["ok"], err_code(res)} == {is_nil(expected), expected}, inspect(params)
      end

      assert {:ok, _} = Hub.users(context.hub)
      %{"id" => bobs} = ok_project(req(bob, "hub.projects.create", %{"name" => "p"}))
      assert_unknown_project(search.(%{"project" => bobs}), search.(%{"project" => @missing}))
    end
  end

  describe "hub.projects" do
    test "create, list, update (name and icon), delete, access, and bounds", context do
      {_, ann} = user(context, "ann")
      {_, bob} = user(context, "bob")
      create = &req(ann, "hub.projects.create", &1)
      list = fn s -> req(s, "hub.projects.list", %{})["result"]["projects"] end
      name = String.duplicate("p", 128)
      mb_name = String.duplicate("p", 126) <> "é"
      icon = String.duplicate("i", 62) <> "é"

      %{"id" => id, "name" => ^name, "icon" => nil} = ok_project(create.(%{"name" => name}))
      mb = ok_project(create.(%{"name" => mb_name, "icon" => icon}))
      assert %{"name" => ^mb_name, "icon" => ^icon} = mb

      upd_raw = &req(ann, "hub.projects.update", Map.put(&1, "project", id))
      upd = &ok_project(upd_raw.(&1))

      bad_names = [String.duplicate("p", 129), String.duplicate("q", 127) <> "é", "", "a\tb", 7]
      bad_icons = [String.duplicate("i", 65), String.duplicate("i", 63) <> "é", "", "a\nb", 7]

      for bad <- [name | bad_names] do
        assert err_code(create.(%{"name" => bad})) == "bad_params", inspect(bad)
      end

      for bad <- bad_icons do
        assert err_code(create.(%{"name" => "x", "icon" => bad})) == "bad_params", inspect(bad)
        assert err_code(upd_raw.(%{"icon" => bad})) == "bad_params", inspect(bad)
      end

      assert err_code(upd_raw.(%{})) == "bad_params"
      assert [%{"id" => ^id, "icon" => nil}, %{"icon" => ^icon}] = list.(ann)
      assert list.(bob) == []

      assert %{"name" => ^name, "icon" => "🚀"} = upd.(%{"icon" => "🚀"})
      assert %{"name" => "renamed", "icon" => "🚀"} = upd.(%{"name" => "renamed"})
      assert [%{"name" => ^mb_name}, %{"icon" => "🚀"}] = list.(ann)
      assert %{"icon" => nil} = upd.(%{"icon" => nil})

      for {op, params} <- [
            {"hub.projects.update", %{"project" => id, "name" => "x"}},
            {"hub.projects.delete", %{"project" => id}}
          ] do
        missing = req(bob, op, %{params | "project" => @missing})
        assert_unknown_project(req(bob, op, params), missing, op)
      end

      assert %{"ok" => true} = req(ann, "hub.projects.delete", %{"project" => id})
    end

    test "a user holds at most 256 projects", context do
      {_, ann} = user(context, "ann")
      for n <- 1..256, do: %{"ok" => true} = req(ann, "hub.projects.create", %{"name" => "p#{n}"})
      assert err_code(req(ann, "hub.projects.create", %{"name" => "p257"})) == "too_many_projects"
    end
  end
end
