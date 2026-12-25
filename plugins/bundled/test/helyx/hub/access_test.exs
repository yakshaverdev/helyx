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
      [
        core: core,
        default_owner: "owner",
        server_token: fn -> @server_token end
      ]
      |> Keyword.merge(hub_opts)
      |> Enum.reject(&is_nil(elem(&1, 1)))

    hub = start_supervised!(Supervisor.child_spec({Hub, opts}, id: :hub))
    transport = start_supervised!({WebSocket, core: core, port: 0, authority: Hub.authority(hub)})
    {:ok, users} = Hub.users(hub)
    %{id: owner} = Enum.find(users, &(&1.name == "owner"))
    %{hub: hub, port: WebSocket.port(transport), owner: owner, core: core, data: data}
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

  defp open(port, token \\ nil) do
    socket = send_hello(port, &hello(&1, token))
    {:frame, %{"type" => "welcome"}} = Client.recv(socket)
    socket
  end

  defp hello(nonce, nil), do: Client.hello(nonce, @server_token)
  defp hello(nonce, token), do: Map.put(Client.hello(nonce, token), "token", token_id(token))
  defp token_id(token), do: hd(String.split(token, "."))

  defp user(hub, name) do
    {:ok, %{id: id}} = Hub.add_user(hub, name)
    {:ok, token} = Hub.create_token(hub, id, "laptop")
    {id, token}
  end

  defp req(socket, op, params \\ %{}, id \\ "r"), do: Client.request(socket, id, op, params)
  defp code(%{"error" => %{"code" => code}}), do: code
  defp me(socket), do: req(socket, "hub.me")["result"]["user"]

  defp live_ids(socket) do
    %{"result" => %{"sessions" => list}} = req(socket, "sessions.live")
    Enum.map(list, & &1["id"])
  end

  defp start_session(socket, id) do
    %{"result" => %{"session" => session}} =
      req(socket, "start", %{"cwd" => File.cwd!(), "model" => "fake/echo"}, id)

    session
  end

  test "hello proves server/user tokens and rejects bad proofs or blank server_token", context do
    # Verify blank/nil server_token closes 4401 on a fresh single-owner DB with zero user tokens.
    server_cases = [
      {"no server_token", nil, @server_token},
      {"nil closure", fn -> nil end, nil},
      {"empty closure", fn -> "" end, nil}
    ]

    for {label, server_token, proof_secret} <- server_cases do
      ctx = restart_serve(context, server_token: server_token)
      socket = send_hello(ctx.port, &Client.hello(&1, proof_secret))
      assert Client.recv(socket) == {:close, 4401}, label
      assert {:ok, [_]} = Hub.users(ctx.hub)
    end

    ctx = restart_serve(context, [])
    {ann, token} = user(ctx.hub, "ann")
    {_bob, revoked} = user(ctx.hub, "bob")
    :ok = Hub.revoke_token(ctx.hub, token_id(revoked))

    assert me(open(ctx.port)) == %{"id" => ctx.owner, "name" => "owner"}
    assert me(open(ctx.port, token)) == %{"id" => ann, "name" => "ann"}

    bad_hellos = [
      {"unknown id", &hello(&1, "AAAAAAAAAAAA." <> String.duplicate("x", 43))},
      {"revoked token", &hello(&1, revoked)},
      {"missing proof", &Map.delete(hello(&1, token), "proof")},
      {"wrong proof", &Map.put(hello(&1, token), "proof", Client.proof(&1, "wrong"))},
      {"user proof on server token",
       &Map.put(Client.hello(&1, nil), "proof", Client.proof(&1, token))}
    ]

    for {label, build} <- bad_hellos do
      assert Client.recv(send_hello(ctx.port, build)) == {:close, 4401}, label
    end
  end

  test "a busy Hub and a Hub that is down close the hello with 4503", context do
    :sys.get_state(context.hub)
    :erlang.suspend_process(context.hub)
    for _ <- 1..1_024, do: send(context.hub, :filler)
    assert Client.recv(send_hello(context.port, &hello(&1, nil))) == {:close, 4503}

    ExUnit.CaptureLog.capture_log(fn ->
      :erlang.resume_process(context.hub)
      :sys.get_state(context.hub)
      stop_supervised!(:hub)
    end)

    assert Client.recv(send_hello(context.port, &hello(&1, nil))) == {:close, 4503}
  end

  test "revoked token or removed user closes with 4403 on next request", context do
    for {op, params} <- [
          {"sessions.live", %{}},
          {"sessions.saved", %{}},
          {"hub.me", %{"x" => 1}},
          {"hub.records.get", %{"session" => @missing}}
        ] do
      {_id, token} = user(context.hub, "u#{System.unique_integer([:positive])}")
      socket = open(context.port, token)
      :ok = Hub.revoke_token(context.hub, token_id(token))
      Client.send_request(socket, "1", op, params)
      assert Client.until_close(socket) == {:close, 4403}, op
    end

    {ann, token} = user(context.hub, "ann")
    socket = open(context.port, token)
    :ok = Hub.remove_user(context.hub, ann)
    Client.send_request(socket, "1", "hub.me", %{})
    assert Client.until_close(socket) == {:close, 4403}
  end

  test "tokens list hides secret; other/missing revoke, bad_params, and self-revoke", context do
    {_ann, token} = user(context.hub, "ann")
    {_bob, bob_token} = user(context.hub, "bob")
    socket = open(context.port, token)
    id = token_id(token)

    assert %{"result" => %{"tokens" => [%{"id" => ^id, "name" => "laptop"} = listed]}} =
             req(socket, "hub.tokens.list")

    assert Enum.sort(Map.keys(listed)) == ~w(created_at id name)

    other = req(socket, "hub.tokens.revoke", %{"token" => token_id(bob_token)})
    missing = req(socket, "hub.tokens.revoke", %{"token" => @missing})
    assert other["error"] == missing["error"]
    assert code(other) == "unknown_token"
    assert code(req(socket, "hub.tokens.revoke", %{"token" => 7})) == "bad_params"
    assert code(req(socket, "hub.me", %{"x" => 1})) == "bad_params"

    Client.send_request(socket, "1", "hub.tokens.revoke", %{"token" => id})
    assert Client.recv(socket) == {:close, 4403}
  end

  test "session privacy, user start ownership, and cwd bounds", context do
    owner = open(context.port)
    owner_session = start_session(owner, "1")
    {_ann, token} = user(context.hub, "ann")
    ann = open(context.port, token)

    assert live_ids(ann) == []

    for {op, params} <- [
          {"subscribe", %{}},
          {"history", %{"instance_id" => "x", "before" => "y"}},
          {"prompt", %{"text" => "hi"}},
          {"steer", %{"text" => "hi"}},
          {"follow_up", %{"text" => "hi"}},
          {"compact", %{}},
          {"answer", %{"ask_id" => "a", "answer" => %{}}},
          {"abort", %{}},
          {"set_model", %{"model" => "fake/echo"}},
          {"stop", %{}}
        ] do
      refused = req(ann, op, Map.put(params, "session", owner_session))
      missing = req(ann, op, Map.put(params, "session", @missing))
      assert refused["error"] == missing["error"], op
      assert code(refused) == "session_not_found", op
    end

    refused = req(ann, "resume", %{"id" => owner_session})
    missing = req(ann, "resume", %{"id" => @missing})
    assert refused["error"] == missing["error"]
    assert code(refused) == "not_found"
    assert live_ids(owner) == [owner_session]

    ann_session = start_session(ann, "2")
    assert live_ids(ann) == [ann_session]
    assert live_ids(owner) == [owner_session]
    assert code(req(owner, "abort", %{"session" => ann_session})) == "session_not_found"
    assert %{"ok" => true} = req(ann, "abort", %{"session" => ann_session})

    for cwd <- ["", "/" <> String.duplicate("d", 4_096)] do
      reply = req(ann, "start", %{"cwd" => cwd, "model" => "fake/echo"})
      assert code(reply) == "bad_params", "cwd #{byte_size(cwd)}"
    end
  end

  test "the first text sets the prompt of the record, cut to 1,024 bytes", context do
    {_ann, token} = user(context.hub, "ann")
    ann = open(context.port, token)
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
        session = start_session(ann, "s#{n}")
        req(ann, "prompt", %{"session" => session, "text" => text}, "p#{n}")
        req(ann, "steer", %{"session" => session, "text" => "second"}, "q#{n}")
        session
      end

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
