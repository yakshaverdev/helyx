defmodule Helyx.Hub.ConnectionsTest do
  use ExUnit.Case, async: true

  alias Helyx.Hub
  alias Helyx.Provider.Fake
  alias Helyx.Test.Events
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir

  @server_token "the server token"

  setup %{tmp_dir: dir} = context do
    File.chmod!(dir, 0o700)
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake], sessions_dir: data}, id: :core)

    opts = [
      core: core,
      default_owner: "owner",
      server_token: fn -> @server_token end,
      store: Map.get(context, :store, Helyx.Hub.Store.SQLite)
    ]

    hub = start_supervised!(Supervisor.child_spec({Hub, opts}, id: :hub))
    transport = start_supervised!({WebSocket, core: core, port: 0, authority: Hub.authority(hub)})
    %{hub: hub, port: WebSocket.port(transport)}
  end

  defp open(port, token \\ nil) do
    {:ok, socket} = Client.upgrade(port)
    Client.send_frame(socket, hello(Client.challenge(socket), token))
    {:frame, %{"type" => "welcome"}} = Client.recv(socket)
    socket
  end

  defp hello(nonce, nil), do: Client.hello(nonce, @server_token)
  defp hello(nonce, token), do: Map.put(Client.hello(nonce, token), "token", token_id(token))

  defp user(context, name) do
    {:ok, %{id: id}} = Hub.add_user(context.hub, name)
    {:ok, token} = Hub.create_token(context.hub, id, "laptop")
    {id, token}
  end

  defp token_id(token), do: hd(String.split(token, "."))
  defp req(socket, op, params \\ %{}), do: Client.request(socket, "r", op, params)

  defp update(socket, id, fields),
    do: req(socket, "hub.records.update", Map.put(fields, "session", id))

  defp start_session(socket) do
    %{"result" => %{"session" => id}} =
      req(socket, "start", %{"cwd" => File.cwd!(), "model" => "fake/echo"})

    id
  end

  defp start_shared(socket) do
    id = start_session(socket)
    %{"ok" => true} = update(socket, id, %{"visibility" => "hub"})
    id
  end

  defp subscribe_as(port, token, id) do
    socket = open(port, token)
    %{"ok" => true} = req(socket, "subscribe", %{"session" => id})
    socket
  end

  test "token revoke and user removal close target connections and shared-record readers",
       context do
    {ann, laptop} = user(context, "ann")
    socket = open(context.port, laptop)
    %{"ok" => true} = req(socket, "subscribe", %{"session" => start_session(socket)})
    :ok = Hub.revoke_token(context.hub, token_id(laptop))
    assert Client.until_close(socket) == {:close, 4403}

    {:ok, peer_a} = Hub.create_token(context.hub, ann, "desktop")
    {:ok, peer_b} = Hub.create_token(context.hub, ann, "phone")
    on_a = open(context.port, peer_a)
    on_b = open(context.port, peer_b)

    assert %{"ok" => true} = req(on_a, "hub.tokens.revoke", %{"token" => token_id(peer_b)})
    assert Client.until_close(on_b) == {:close, 4403}
    assert %{"ok" => true} = req(on_a, "hub.me")

    Client.send_request(on_a, "1", "hub.tokens.revoke", %{"token" => token_id(peer_a)})
    assert Client.recv(on_a) == {:close, 4403}

    {:ok, t1} = Hub.create_token(context.hub, ann, "tab")
    {:ok, t2} = Hub.create_token(context.hub, ann, "watch")
    sockets = [open(context.port, t1), open(context.port, t2)]
    :ok = Hub.remove_user(context.hub, ann)
    for s <- sockets, do: assert(Client.until_close(s) == {:close, 4403})

    {bob_id, bob_token} = user(context, "bob")
    {_carol, carol_token} = user(context, "carol")
    id = start_shared(open(context.port, bob_token))
    carol = subscribe_as(context.port, carol_token, id)
    owner = open(context.port)

    :ok = Hub.remove_user(context.hub, bob_id)
    assert Client.until_close(carol) == {:close, 4403}
    assert %{"ok" => true} = req(owner, "hub.me")
  end

  test "hub record privacy/delete closes readers; failed proof, benign updates, and drops",
       context do
    {_ann, ann_token} = user(context, "ann")
    {_bob, bob_token} = user(context, "bob")

    {:ok, bad} = Client.upgrade(context.port)
    nonce = Client.challenge(bad)
    Client.send_frame(bad, Map.put(Client.hello(nonce, "wrong"), "token", token_id(ann_token)))
    assert Client.recv(bad) == {:close, 4401}
    Events.wait_until(fn -> :sys.get_state(context.hub).connections == %{} end)

    ann = open(context.port, ann_token)
    bob = open(context.port, bob_token)
    id = start_session(ann)
    %{"ok" => true} = update(ann, id, %{"title" => "t"})
    assert %{"ok" => true} = req(bob, "hub.me")

    Events.wait_until(fn -> map_size(:sys.get_state(context.hub).connections) == 2 end)
    :gen_tcp.close(bob)
    Events.wait_until(fn -> map_size(:sys.get_state(context.hub).connections) == 1 end)

    %{"ok" => true} = update(ann, id, %{"visibility" => "hub"})
    bob = subscribe_as(context.port, bob_token, id)
    assert %{"ok" => true} = update(ann, id, %{"visibility" => "private"})
    assert Client.until_close(bob) == {:close, 4403}
    assert %{"ok" => true} = req(ann, "hub.me")

    %{"ok" => true} = update(ann, id, %{"visibility" => "hub"})
    bob = open(context.port, bob_token)
    %{"ok" => true} = req(bob, "hub.records.get", %{"session" => id})
    ann_sub = subscribe_as(context.port, ann_token, id)
    assert %{"ok" => true} = req(ann, "hub.records.delete", %{"session" => id})
    assert Client.until_close(bob) == {:close, 4403}
    assert Client.until_close(ann_sub) == {:close, 4403}
    assert %{"ok" => true} = req(ann, "hub.me")

    # Deleting a private record also revokes the prior owner's open session subscription.
    priv_id = start_session(ann)
    ann_priv_sub = subscribe_as(context.port, ann_token, priv_id)
    assert %{"ok" => true} = req(ann, "hub.records.delete", %{"session" => priv_id})
    assert Client.until_close(ann_priv_sub) == {:close, 4403}
    owner = open(context.port)
    assert %{"ok" => true} = req(owner, "prompt", %{"session" => priv_id, "text" => "secret"})
    assert %{"ok" => true} = req(ann, "hub.me")
  end

  # A store that fails one access read of a record after the flag of the test is set.
  defmodule FailOnce do
    alias Helyx.Hub.Store.SQLite

    for {name, arity} <- SQLite.__info__(:functions), name != :access do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: SQLite.unquote(name)(unquote_splicing(args))
    end

    def access(db, id) do
      if :persistent_term.get({__MODULE__, db}, false) do
        :persistent_term.erase({__MODULE__, db})
        {:error, :failed}
      else
        SQLite.access(db, id)
      end
    end
  end

  @tag store: FailOnce
  test "a read that fails before a change that commits closes every user but its maker",
       context do
    {_ann, ann_token} = user(context, "ann")
    {_bob, bob_token} = user(context, "bob")
    ann = open(context.port, ann_token)
    id = start_shared(ann)
    bob = subscribe_as(context.port, bob_token, id)

    %{db: db} = :sys.get_state(context.hub)
    :persistent_term.put({FailOnce, db}, true)

    assert %{"ok" => true} = update(ann, id, %{"visibility" => "private"})
    assert Client.until_close(bob) == {:close, 4403}
    assert %{"ok" => true} = req(ann, "hub.me")
  end
end
