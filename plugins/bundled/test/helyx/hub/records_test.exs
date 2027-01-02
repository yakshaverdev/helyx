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

  setup %{tmp_dir: dir} do
    core = :"core_#{System.unique_integer([:positive])}"
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)
    core_opts = [name: core, plugins: [Fake, Helyx.Test.Tool.Block], sessions_dir: data]

    start_supervised!({Helyx.Core, core_opts}, id: :core)

    hub_opts = [core: core, server_token: fn -> @server_token end]
    hub = start_supervised!(Supervisor.child_spec({Hub, hub_opts}, id: :hub))
    transport = start_supervised!({WebSocket, core: core, port: 0, authority: Hub.authority(hub)})
    %{hub: hub, port: WebSocket.port(transport), core: core}
  end

  defp open(port), do: Client.open(port, @server_token)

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

  defp page_all(search, cursor \\ nil) do
    params = if cursor, do: %{"limit" => 2, "after" => cursor}, else: %{"limit" => 2}
    %{"result" => %{"items" => items, "next" => next}} = search.(params)
    ids = Enum.map(items, & &1["session"])
    if next, do: [ids | page_all(search, next)], else: [ids]
  end

  describe "hub.records" do
    test "get returns fields, prompt updates, child parent link, and omits owner/visibility/stored",
         context do
      owner = open(context.port)
      own = start(owner)
      rec = record(owner, own)
      assert rec["session"] == own
      assert %{"labels" => [], "title" => "", "created_at" => at} = rec
      assert is_integer(at)
      refute Map.has_key?(rec, "owner")
      refute Map.has_key?(rec, "visibility")
      refute Map.has_key?(rec, "stored")

      assert %{"ok" => true} = req(owner, "prompt", %{"session" => own, "text" => "first words"})
      wait_rec(owner, own, &(&1["status"] == "idle" and &1["prompt"] == "first words"))

      own_rec = record(owner, own)
      assert %{"model" => "fake/echo", "prompt" => "first words", "status" => "idle"} = own_rec
      assert %{"parent" => nil} = own_rec
      assert own_rec["cwd"] == File.cwd!()
      assert is_integer(own_rec["active_at"])

      # Child session parent link comes from Core's parent_session_id even after metadata reset.
      link = %{session_id: own, call_id: "call-1"}
      expected = %{"session" => own, "kind" => "child"}

      {:ok, child} =
        Helyx.Sessions.start(context.core, cwd: File.cwd!(), model: "fake/echo", parent: link)

      wait_rec(owner, child.id, &(&1["parent"] == expected))
      assert record(owner, child.id)["status"] == "idle"
      assert %{"ok" => true} = req(owner, "hub.records.delete", %{"session" => child.id})
      wait_rec(owner, child.id, &(&1["parent"] == expected))

      # Forked session carries parent kind "fork" over wire and Hub records.
      assert %{"ok" => true, "result" => %{"session" => forked_id}} =
               req(owner, "fork", %{"session" => own})

      fork_parent = %{"session" => own, "kind" => "fork"}
      wait_rec(owner, forked_id, &(&1["parent"] == fork_parent))
      assert record(owner, forked_id)["status"] == "idle"
      assert record(owner, forked_id)["prompt"] == "first words"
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

    test "update bounds, projects, and delete metadata reset", context do
      owner = open(context.port)
      session = start(owner)
      upd = &ok_record(update(owner, session, &1))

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
            %{"visibility" => "hub"},
            %{"archived" => "yes"},
            %{"project" => 7},
            %{"other" => 1}
          ] do
        assert err_code(update(owner, session, fields)) == "bad_params", inspect(fields)
      end

      assert upd.(%{"title" => ""})["title"] == ""
      assert %{"labels" => [long]} = upd.(%{"labels" => [String.duplicate("l", 62) <> "é"]})
      assert byte_size(long) == 64

      %{"id" => mine} = ok_project(req(owner, "hub.projects.create", %{"name" => "web"}))

      updated =
        upd.(%{
          "title" => String.duplicate("t", 254) <> "é",
          "labels" => Enum.map(1..16, &"l#{&1}") ++ ["l1"],
          "archived" => true,
          "project" => mine
        })

      assert length(updated["labels"]) == 16 and byte_size(updated["title"]) == 256
      assert %{"archived" => true, "project" => ^mine} = updated

      assert err_code(update(owner, session, %{"project" => @missing})) == "unknown_project"
      assert %{"project" => nil} = upd.(%{"project" => nil})
      assert %{"project" => ^mine} = upd.(%{"project" => mine})
      assert %{"ok" => true} = req(owner, "hub.projects.delete", %{"project" => mine})
      assert %{"project" => nil} = record(owner, session)

      # Deleting a record resets Hub metadata and labels while preserving the session row.
      assert upd.(%{"title" => "mine", "labels" => ["keep"]})["title"] == "mine"
      assert %{"ok" => true} = req(owner, "hub.records.delete", %{"session" => session})
      assert %{"title" => "", "labels" => [], "archived" => false} = record(owner, session)
    end
  end

  describe "session.organize" do
    test "actions, derived inbox, unread/mark_read, feed change, and bounds", context do
      owner = open(context.port)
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
    test "deleted sessions cascade their record and match missing", context do
      owner = open(context.port)
      running = start(owner)

      assert :ok =
               Helyx.Store.execute(
                 Helyx.Core.store(context.core),
                 "DELETE FROM sessions WHERE id = ?1",
                 [running]
               )

      assert_missing_eq(owner, "hub.records.get", running)
      assert_missing_eq(owner, "hub.records.update", running, %{"title" => "t"})
      assert {:ok, _} = Hub.peers(context.hub)
    end
  end

  describe "hub.records.search" do
    test "filters, paging, and param bounds", context do
      owner = open(context.port)
      sessions = for _ <- 1..5, do: start(owner)
      [s1, s2, s3 | _] = sessions
      update(owner, s1, %{"title" => "Release Notes", "labels" => ["release"]})
      update(owner, s2, %{"title" => "release plan", "labels" => ["release", "plan"]})
      update(owner, s3, %{"archived" => true})

      ids = fn res -> Enum.map(res["result"]["items"], & &1["session"]) end
      search = &req(owner, "hub.records.search", &1)

      for {params, expected} <- [
            {%{"query" => "RELEASE"}, [s1, s2]},
            {%{"labels" => ["release", "plan"]}, [s2]},
            {%{"archived" => true}, [s3]}
          ] do
        got = ids.(search.(params))
        assert Enum.sort(got) == Enum.sort(expected), inspect(params)
      end

      pages = page_all(search)
      assert pages |> List.flatten() |> Enum.sort() == Enum.sort(sessions)
      assert Enum.all?(pages, &(length(&1) <= 2))

      for {params, expected} <- [
            {%{"limit" => 0}, "bad_params"},
            {%{"limit" => 257}, "bad_params"},
            {%{"after" => "x"}, "bad_params"},
            {%{"after" => "1:short"}, "bad_params"},
            {%{"after" => "9223372036854775808:AAAAAAAAAAAA"}, "bad_params"},
            {%{"query" => String.duplicate("q", 257)}, "bad_params"},
            {%{"query" => String.duplicate("q", 255) <> "é"}, "bad_params"},
            {%{"mine" => true}, "bad_params"},
            {%{"other" => 1}, "bad_params"},
            {%{"limit" => 256, "query" => String.duplicate("q", 256)}, nil},
            {%{"limit" => 1, "query" => String.duplicate("q", 254) <> "é"}, nil},
            {%{"after" => "9223372036854775807:AAAAAAAAAAAA"}, nil}
          ] do
        res = search.(params)
        assert {res["ok"], err_code(res)} == {is_nil(expected), expected}, inspect(params)
      end

      assert err_code(search.(%{"project" => @missing})) == "unknown_project"
    end
  end

  describe "hub.projects" do
    test "create, list, update (name and icon), delete, and bounds", context do
      owner = open(context.port)
      create = &req(owner, "hub.projects.create", &1)
      list = fn s -> req(s, "hub.projects.list", %{})["result"]["projects"] end
      name = String.duplicate("p", 128)
      mb_name = String.duplicate("p", 126) <> "é"
      icon = String.duplicate("i", 62) <> "é"

      %{"id" => id, "name" => ^name, "icon" => nil} = ok_project(create.(%{"name" => name}))
      mb = ok_project(create.(%{"name" => mb_name, "icon" => icon}))
      assert %{"name" => ^mb_name, "icon" => ^icon} = mb

      upd_raw = &req(owner, "hub.projects.update", Map.put(&1, "project", id))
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
      assert [%{"id" => ^id, "icon" => nil}, %{"icon" => ^icon}] = list.(owner)

      assert %{"name" => ^name, "icon" => "🚀"} = upd.(%{"icon" => "🚀"})
      assert %{"name" => "renamed", "icon" => "🚀"} = upd.(%{"name" => "renamed"})
      assert [%{"name" => ^mb_name}, %{"icon" => "🚀"}] = list.(owner)
      assert %{"icon" => nil} = upd.(%{"icon" => nil})

      assert err_code(req(owner, "hub.projects.update", %{"project" => @missing, "name" => "x"})) ==
               "unknown_project"

      assert err_code(req(owner, "hub.projects.delete", %{"project" => @missing})) ==
               "unknown_project"

      assert %{"ok" => true} = req(owner, "hub.projects.delete", %{"project" => id})
    end

    test "holds at most 256 projects", context do
      owner = open(context.port)

      for n <- 1..256,
          do: %{"ok" => true} = req(owner, "hub.projects.create", %{"name" => "p#{n}"})

      assert err_code(req(owner, "hub.projects.create", %{"name" => "p257"})) ==
               "too_many_projects"
    end
  end
end
