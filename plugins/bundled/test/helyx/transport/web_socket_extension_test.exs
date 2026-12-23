defmodule Helyx.Transport.WebSocketExtensionTest do
  use ExUnit.Case, async: false

  alias Helyx.Hub
  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket
  alias Helyx.Transport.WebSocket.{Extension, Ops}

  @moduletag :tmp_dir
  @token "server token"

  defmodule Product do
    @behaviour Extension

    def ops(opts) do
      session = %{"session" => {:required, :string}}
      ping = %{access: :credential, params: %{"value" => {:optional, &pos/1}}, slot?: true}

      Keyword.get(opts, :ops, %{
        "crm.ping" => ping,
        "crm.read" => %{access: :read, params: session},
        "crm.write" => %{access: :write, params: session},
        "crm.admin" => %{access: :operator, params: %{}}
      })
    end

    defp pos(n) when is_integer(n) and n > 0, do: {:ok, Integer.to_string(n)}
    defp pos(_), do: :error

    def start_params(opts), do: Keyword.get(opts, :start, %{"account" => {:optional, &pos/1}})

    def prepare_start(%{"account" => account} = values, _env, opts) do
      if opts[:fail_account] == account,
        do: {:error, "start_failed", "account blocked"},
        else: {:ok, Map.put(values, "cwd", opts[:dir]), %{"account" => account}}
    end

    def prepare_start(values, _env, _opts), do: {:ok, values, %{}}

    def run(_op, values, _env, opts) do
      if pid = opts[:notify], do: send(pid, :ran)
      if fun = opts[:answer], do: fun.(values), else: {:ok, values}
    end
  end

  defmodule Secondary do
    @behaviour Extension
    def id, do: "billing"
    def ops(_opts), do: %{"billing.status" => %{access: :credential, params: %{}}}
    def run("billing.status", _values, _env, _opts), do: {:ok, %{"status" => "ok"}}
  end

  defmodule DuplicateId do
    @behaviour Extension
    def id, do: "billing"
    def ops(_opts), do: %{"billing.extra" => %{access: :credential, params: %{}}}
    def run(_, _, _, _), do: :ok
  end

  defmodule BadId do
    @behaviour Extension
    def id, do: "Bad-Name!"
    def ops(_opts), do: %{"bad.op" => %{access: :credential, params: %{}}}
    def run(_, _, _, _), do: :ok
  end

  defmodule ReservedId do
    @behaviour Extension
    def id, do: "voice"
    def ops(_opts), do: %{"custom.voice" => %{access: :credential, params: %{}}}
    def run(_, _, _, _), do: :ok
  end

  defmodule DenyAuthority do
    @behaviour WebSocket.Authority
    def hello(_, _), do: {:ok, :caller}
    def access(_, _, _, _), do: {:error, "forbidden"}
    def check(_, _, _, params), do: {:ok, params}
    def run(_, _, _, _), do: {:error, "forbidden"}
    def result(_, _, _, _, _), do: :ok
    def release(_, _, _, _), do: :ok
  end

  defmodule Legacy do
    @behaviour WebSocket.Authority
    def hello(_, _), do: :error
    def check(_, _, _, _), do: {:close, 4403}
    def run(_, _, _, _), do: {:close, 4403}
    def result(_, _, _, _, _), do: {:close, 4403}
    def release(_, _, _, _), do: :ok
  end

  defp invalid(entries, authority \\ nil) do
    assert {:error, :invalid_options} =
             WebSocket.start_link(core: :none, port: 0, extensions: entries, authority: authority)
  end

  defp token, do: @token
  defp req(socket, op, params \\ %{}), do: Client.request(socket, "request", op, params)
  defp set_answer(agent, value), do: Agent.update(agent, fn _ -> value end)

  defp open_ws(core, opts) do
    ws = start_supervised!({WebSocket, [core: core, port: 0] ++ opts}, id: make_ref())
    Client.open(WebSocket.port(ws))
  end

  defp serve(%{tmp_dir: dir}) do
    core = :"extension_#{System.unique_integer([:positive])}"
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)
    start_supervised!({Helyx.Core, name: core, plugins: [Fake], sessions_dir: data}, id: :core)

    hub_opts = [core: core, default_owner: "owner", server_token: &token/0, max_live_sessions: 1]
    hub = start_supervised!({Hub, hub_opts}, id: :hub)
    ext = [{Product, dir: dir, fail_account: "1"}]
    ws_opts = [core: core, port: 0, authority: Hub.authority(hub), extensions: ext]
    port = WebSocket.port(start_supervised!({WebSocket, ws_opts}))
    %{core: core, hub: hub, port: port, owner: Client.open(port, @token)}
  end

  defp open_user(hub, port, name) do
    {:ok, %{id: user}} = Hub.add_user(hub, name)
    {:ok, token} = Hub.create_token(hub, user, "phone")
    token_id = hd(String.split(token, "."))
    {:ok, socket} = Client.upgrade(port)
    hello = Map.put(Client.hello(Client.challenge(socket), token), "token", token_id)
    Client.send_frame(socket, hello)
    {:frame, %{"type" => "welcome"}} = Client.recv(socket)
    {socket, token_id}
  end

  test "validates extension registrations, specs, reserved names, and binding facts" do
    assert {:error, :invalid_options} = WebSocket.start_link(core: :none, port: 0, coding: true)
    cred = %{access: :credential, params: %{}}

    for {entries, authority} <- [
          {[String], nil},
          {[Product], {Legacy, nil}},
          {[Product, {Product, start: %{}}], nil},
          {[Product, {Product, ops: %{}}], nil},
          {[{Product, start: %{"cwd" => {:optional, :string}}}], nil},
          {[{Product, start: %{"custom" => {:required, :string}}}], nil},
          {[BadId], nil},
          {[ReservedId], nil},
          {[Secondary, DuplicateId], nil}
        ] do
      invalid(entries, authority)
    end

    reserved = ~w(
      start voice.transcribe pair.other subscribe unsubscribe
      records.other hub.other session.organize
    )

    for name <- reserved, do: invalid([{Product, ops: %{name => cred}}])

    for spec <- [
          %{params: %{}},
          %{params: %{}, access: :other},
          %{params: %{}, access: :read},
          %{params: %{"session" => {:optional, :string}}, access: :write},
          %{params: %{"session" => {:required, :int}}, access: :read},
          Map.put(cred, :slot?, 1),
          Map.put(cred, :deadline, 0),
          Map.put(cred, :deadline, :infinity),
          Map.put(cred, :deadline, 300_001),
          %{cred | params: %{"id" => {:required, :unknown}}}
        ] do
      invalid([{Product, ops: %{"invalid" => spec}}])
    end

    bounded = {Product, ops: %{"bounded" => Map.put(cred, :deadline, 300_000)}}
    assert {:ok, _} = Extension.index([bounded], nil)

    # Cap registered extension ids at 61 so adding mobile/push/voice never exceeds 64 advertised names.
    many =
      for i <- 1..62 do
        mod = Module.concat(__MODULE__, :"CapExt#{i}")
        id = "ext_#{i}"

        unless Code.ensure_loaded?(mod) do
          Module.create(
            mod,
            quote do
              @behaviour Helyx.Transport.WebSocket.Extension
              def id, do: unquote(id)
              def ops(_opts), do: %{}
              def run(_, _, _, _), do: :ok
            end,
            Macro.Env.location(__ENV__)
          )
        end

        mod
      end

    assert {:ok, %{names: names}} = Extension.index(Enum.take(many, 61), nil)
    assert length(names) == 61
    assert {:error, :invalid_options} = Extension.index(many, nil)
    assert {:error, "forbidden"} = Helyx.Hub.Access.access(nil, nil, :unknown, %{})
    assert {:error, "forbidden"} = Helyx.Hub.Access.access(nil, nil, :read, %{})

    {:ok, extensions} = Extension.index([Product], nil)
    env = %{core: :none, extensions: extensions}
    assert {:ok, %{deadline: 6_000, slot?: false}} = Ops.bind(env, "crm.admin", %{})
    assert :bad_params = Ops.bind(env, "start", %{"cwd" => "/", "account" => -1})
  end

  test "standalone extensions compose modules, bind casters, map errors, and honor authority" do
    core = :"extension_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake]}, id: :core)
    answer = start_supervised!({Agent, fn -> nil end})
    responder = fn values -> Agent.get(answer, &(&1 || {:ok, values})) end
    socket = open_ws(core, extensions: [{Product, answer: responder}, Secondary])

    # Welcome advertises sorted extension & optional server capability names, omitting the key when empty.
    bare_ws = start_supervised!({WebSocket, core: core, port: 0}, id: make_ref())
    {:ok, bare_sock} = Client.upgrade(WebSocket.port(bare_ws))
    Client.send_frame(bare_sock, Client.hello(Client.challenge(bare_sock), nil))

    assert {:frame, %{"type" => "welcome", "protocol" => _} = bare_welcome} =
             Client.recv(bare_sock)

    refute Map.has_key?(bare_welcome, "extensions")
    :gen_tcp.close(bare_sock)

    ext_ws =
      start_supervised!(
        {WebSocket, core: core, port: 0, extensions: [Secondary], push: self()},
        id: make_ref()
      )

    {:ok, ext_sock} = Client.upgrade(WebSocket.port(ext_ws))
    Client.send_frame(ext_sock, Client.hello(Client.challenge(ext_sock), nil))

    assert {:frame, %{"type" => "welcome", "extensions" => ["billing", "push"]}} =
             Client.recv(ext_sock)

    :gen_tcp.close(ext_sock)

    assert %{"result" => %{"value" => "2"}} = req(socket, "crm.ping", %{"value" => 2})
    assert %{"result" => %{"status" => "ok"}} = req(socket, "billing.status")

    for {reply, code, text} <- [
          {{:error, :session_not_found}, "session_not_found", "session not found"},
          {{:error, :bad_params}, "bad_params",
           "a param is missing, of the wrong type, or unknown"},
          {{:error, "custom", "details"}, "custom", "details"}
        ] do
      set_answer(answer, reply)

      assert %{"ok" => false, "error" => %{"code" => "bad_params"}} =
               req(socket, "crm.ping", %{"value" => -1})

      assert %{"ok" => false, "error" => err} = req(socket, "crm.ping")
      assert err == %{"code" => code, "text" => text}
    end

    :gen_tcp.close(socket)

    deny_opts = [authority: {DenyAuthority, nil}, extensions: [{Product, notify: self()}]]
    denied = open_ws(core, deny_opts)
    assert %{"ok" => false, "error" => %{"code" => "forbidden"}} = req(denied, "crm.ping")
    refute_receive :ran
    :gen_tcp.close(denied)
  end

  test "Hub enforces extension access, start hooks, slot release, and revocation", context do
    %{hub: hub, port: port, owner: owner, core: core} = serve(context)
    {ann, token_id} = open_user(hub, port, "ann")
    cwd = context.tmp_dir

    assert %{"result" => %{"value" => "1"}} = req(ann, "crm.ping", %{"value" => 1})

    assert %{"ok" => false, "error" => %{"code" => "bad_params"}} =
             req(ann, "crm.ping", %{"value" => 0})

    assert %{"ok" => false, "error" => %{"code" => "forbidden"}} = req(ann, "crm.admin")
    assert %{"ok" => true} = req(owner, "crm.admin")

    # Failing prepare_start returns start_failed and immediately frees ann's only Hub slot.
    assert %{
             "ok" => false,
             "error" => %{"code" => "start_failed", "text" => "account blocked"}
           } = req(ann, "start", %{"cwd" => cwd, "model" => "fake/echo", "account" => 1})

    # Same user retries immediately (proving slot release); prepare_start rewrites cwd and reply.
    params = %{"cwd" => File.cwd!(), "model" => "fake/echo", "account" => 7}
    assert %{"result" => %{"session" => id, "account" => "7"} = reply} = req(ann, "start", params)
    assert map_size(reply) == 2
    assert [%{id: ^id, cwd: ^cwd}] = Helyx.Sessions.list_live(core)

    assert %{"result" => %{"record" => %{"cwd" => ^cwd}}} =
             req(ann, "hub.records.get", %{"session" => id})

    session = %{"session" => id}

    for op <- ~w(crm.read crm.write) do
      assert %{"ok" => true} = req(ann, op, session)

      assert %{"ok" => false, "error" => %{"code" => "session_not_found"}} =
               req(owner, op, session)
    end

    assert %{"ok" => true} = req(ann, "stop", session)
    assert %{"ok" => true} = req(ann, "crm.write", session)
    assert Helyx.Sessions.list_live(core) == []

    :ok = Hub.revoke_token(hub, token_id)
    Client.send_request(ann, "revoked", "crm.ping", %{})
    assert {:close, 4403} = Client.until_close(ann)
    :gen_tcp.close(ann)

    # Starts without optional extension params also succeed.
    assert %{"result" => %{"session" => _id}} =
             req(owner, "start", %{"cwd" => cwd, "model" => "fake/echo"})

    :gen_tcp.close(owner)
  end
end
