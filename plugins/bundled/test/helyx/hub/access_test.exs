defmodule Helyx.Hub.AccessTest do
  use ExUnit.Case, async: true

  alias Helyx.Hub
  alias Helyx.Hub.Store.SQLite
  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir

  @server_token "the server token"
  @missing "AAAAAAAAAAAA"

  setup :serve

  defp serve(%{tmp_dir: dir}, hub_opts \\ []) do
    File.chmod!(dir, 0o700)
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake], sessions_dir: data}, id: :core)

    opts =
      [core: core, server_token: fn -> @server_token end]
      |> Keyword.merge(hub_opts)
      |> Enum.reject(&is_nil(elem(&1, 1)))

    hub = start_supervised!(Supervisor.child_spec({Hub, opts}, id: :hub))
    transport = start_supervised!({WebSocket, core: core, port: 0, authority: Hub.authority(hub)})
    %{hub: hub, port: WebSocket.port(transport), core: core, data: data}
  end

  defp restart_serve(context, hub_opts) do
    for id <- [WebSocket, :hub, :core], do: stop_supervised!(id)
    serve(context, hub_opts)
  end

  defp send_hello(port, build) do
    {:ok, socket} = Client.upgrade(port)
    Client.send_frame(socket, build.(Client.challenge(socket)))
    socket
  end

  defp open(port), do: Client.open(port, @server_token)

  defp req(socket, op, params \\ %{}, id \\ "r"), do: Client.request(socket, id, op, params)
  defp code(%{"error" => %{"code" => code}}), do: code

  defp start_session(socket, id) do
    %{"result" => %{"session" => session}} =
      req(socket, "start", %{"cwd" => File.cwd!(), "model" => "fake/echo"}, id)

    session
  end

  test "hello proves server_token and rejects non-nil token, bad proofs, or blank server_token",
       context do
    server_cases = [
      {"no server_token", nil, @server_token},
      {"nil closure", fn -> nil end, nil},
      {"empty closure", fn -> "" end, nil}
    ]

    for {label, server_token, proof_secret} <- server_cases do
      ctx = restart_serve(context, server_token: server_token)
      socket = send_hello(ctx.port, &Client.hello(&1, proof_secret))
      assert Client.recv(socket) == {:close, 4401}, label
    end

    ctx = restart_serve(context, [])
    owner = open(ctx.port)
    assert %{"ok" => true} = req(owner, "sessions.live")

    bad_hellos = [
      {"non-nil token rejected", &Map.put(Client.hello(&1, @server_token), "token", "u1")},
      {"missing proof", &Map.delete(Client.hello(&1, @server_token), "proof")},
      {"wrong proof", &Map.put(Client.hello(&1, @server_token), "proof", Client.proof(&1, "no"))}
    ]

    for {label, build} <- bad_hellos do
      assert Client.recv(send_hello(ctx.port, build)) == {:close, 4401}, label
    end
  end

  test "missing sessions answer session_not_found and start validates cwd", context do
    owner = open(context.port)

    assert code(req(owner, "hub.records.get", %{"session" => @missing})) == "session_not_found"
    assert code(req(owner, "abort", %{"session" => @missing})) == "session_not_found"
    assert code(req(owner, "resume", %{"id" => @missing})) == "not_found"

    assert code(req(owner, "start", %{"cwd" => "bad\0cwd", "model" => "fake/echo"})) ==
             "invalid_cwd"
  end

  test "the first text sets the prompt of the record and saved list, cut to 1,024 bytes",
       context do
    owner = open(context.port)
    a = &String.duplicate("a", &1)

    cases = [
      {a.(1_024), a.(1_024)},
      {a.(1_025), a.(1_024)},
      {a.(1_023) <> "é and more", a.(1_023)},
      {a.(1_022) <> "€", a.(1_022)},
      {a.(1_021) <> "😀", a.(1_021)},
      {a.(1_020) <> "😀", a.(1_020) <> "😀"}
    ]

    sessions =
      for {{text, _}, n} <- Enum.with_index(cases) do
        session = start_session(owner, "s#{n}")
        req(owner, "prompt", %{"session" => session, "text" => text}, "p#{n}")
        req(owner, "steer", %{"session" => session, "text" => "second"}, "q#{n}")
        session
      end

    %{"result" => %{"items" => saved}} = req(owner, "sessions.saved", %{"limit" => 256})
    by_id = Map.new(saved, &{&1["id"], &1["prompt"]})

    for {session, {_text, prompt}} <- Enum.zip(sessions, cases) do
      assert by_id[session] == prompt
    end

    # Equal updated_at ties: folder resume picks the exact same newest session as sessions.saved.
    for id <- sessions, do: assert(%{"ok" => true} = req(owner, "stop", %{"session" => id}))
    {:ok, raw} = Exqlite.Sqlite3.open(Helyx.Store.db_path(context.data))
    :ok = Exqlite.Sqlite3.execute(raw, "UPDATE sessions SET updated_at = 2000000000")
    :ok = Exqlite.Sqlite3.close(raw)

    %{"ok" => true, "result" => %{"items" => [first | _]}} =
      req(owner, "sessions.saved", %{"cwd" => File.cwd!(), "limit" => 20})

    assert %{"ok" => true, "result" => %{"session" => resumed}} =
             req(owner, "resume", %{"cwd" => File.cwd!()})

    assert resumed == first["id"]

    stop_supervised!(WebSocket)
    stop_supervised!(:hub)
    {:ok, db} = SQLite.open(path: Helyx.Store.db_path(context.data))

    for {session, {_text, prompt}} <- Enum.zip(sessions, cases) do
      {:ok, record} = SQLite.record(db, session)
      assert {record.prompt, record.model} == {prompt, "fake/echo"}
    end

    :ok = SQLite.close(db)
  end
end
