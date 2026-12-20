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

      Keyword.get(opts, :ops, %{
        "crm.ping" => %{
          access: :credential,
          params: %{"value" => {:optional, &positive/1}},
          slot?: true
        },
        "crm.read" => %{access: :read, params: session},
        "crm.write" => %{access: :write, params: session},
        "crm.admin" => %{access: :operator, params: %{}}
      })
    end

    defp positive(n) when is_integer(n) and n > 0, do: {:ok, Integer.to_string(n)}
    defp positive(_), do: :error

    def start_params(opts),
      do: Keyword.get(opts, :start, %{"account" => {:optional, &positive/1}})

    def prepare_start(%{"account" => account} = values, _env, opts),
      do: {:ok, Map.put(values, "cwd", opts[:dir]), %{"account" => account}}

    def prepare_start(values, _, _), do: {:ok, values, %{}}

    def run(_op, values, _env, opts), do: Keyword.get(opts, :answer, {:ok, values})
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

  test "rejects invalid modules, names, duplicate registrations and an incompatible authority" do
    invalid([String])
    invalid([Product], {Legacy, nil})
    invalid([Product, {Product, start: %{}}])
    invalid([Product, {Product, ops: %{}}])
    invalid([{Product, start: %{"cwd" => {:optional, :string}}}])
    invalid([{Product, start: %{"custom" => {:required, :string}}}])

    for name <-
          ~w(start voice.transcribe pair.other subscribe unsubscribe records.other hub.other session.organize) do
      invalid([{Product, ops: %{name => %{access: :credential, params: %{}}}}])
    end
  end

  test "rejects incomplete access and invalid operation facts" do
    for spec <- [
          %{params: %{}},
          %{params: %{}, access: :other},
          %{params: %{}, access: :read},
          %{params: %{"session" => {:optional, :string}}, access: :write},
          %{params: %{"session" => {:required, :int}}, access: :read},
          %{params: %{}, access: :credential, slot?: 1},
          %{params: %{}, access: :credential, deadline: 0},
          %{params: %{"id" => {:required, :unknown}}, access: :credential}
        ] do
      invalid([{Product, ops: %{"invalid" => spec}}])
    end
  end

  test "binding validates custom parameters and preserves encoder and deadline facts" do
    {:ok, extensions} = Extension.index([Product, Extension.Coding], nil)
    env = %{core: :none, extensions: extensions}
    assert {:ok, %{deadline: 20_000, slot?: true}} = Ops.bind(env, "files.tree", %{"cwd" => "/"})
    assert {:ok, %{deadline: 6_000, slot?: false}} = Ops.bind(env, "crm.admin", %{})
    assert :bad_params = Ops.bind(env, "git.diff", %{"cwd" => "/", "scope" => "invalid"})

    assert :bad_params =
             Ops.bind(env, "start", %{
               "cwd" => "/",
               "worktree" => %{"branch" => "a", "extra" => true}
             })

    assert :bad_params = Ops.bind(env, "start", %{"cwd" => "/", "account" => -1})
  end

  test "standalone operations keep the bound caster and wire errors" do
    core = :"extension_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake]}, id: :core)

    for {answer, expected} <- [
          {{:error, :session_not_found},
           %{"code" => "session_not_found", "text" => "session not found"}},
          {{:error, :bad_params},
           %{
             "code" => "bad_params",
             "text" => "a param is missing, of the wrong type, or unknown"
           }},
          {{:error, "custom", "details"}, %{"code" => "custom", "text" => "details"}}
        ] do
      ws =
        start_supervised!(
          {WebSocket, core: core, port: 0, extensions: [{Product, answer: answer}]},
          id: answer
        )

      socket = Client.open(WebSocket.port(ws))
      assert %{"error" => %{"code" => "bad_params"}} = req(socket, "crm.ping", %{"value" => -1})
      assert %{"error" => ^expected} = req(socket, "crm.ping")
    end
  end

  defp serve(%{tmp_dir: dir}) do
    core = :"extension_#{System.unique_integer([:positive])}"
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)
    start_supervised!({Helyx.Core, name: core, plugins: [Fake], sessions_dir: data}, id: :core)

    hub =
      start_supervised!(
        {Hub,
         core: core, default_owner: "owner", server_token: fn -> @token end, max_live_sessions: 1},
        id: :hub
      )

    ws =
      start_supervised!(
        {WebSocket,
         core: core,
         port: 0,
         authority: Hub.authority(hub),
         extensions: [{Product, dir: dir}, Extension.Coding]}
      )

    port = WebSocket.port(ws)
    %{core: core, hub: hub, port: port, owner: Client.open(port, @token)}
  end

  defp req(socket, op, params \\ %{}), do: Client.request(socket, "request", op, params)

  test "Hub grants extension access by credential, session and operator status", context do
    %{hub: hub, port: port, owner: owner, core: core} = serve(context)
    {:ok, %{id: user}} = Hub.add_user(hub, "ann")
    {:ok, token} = Hub.create_token(hub, user, "phone")
    token_id = hd(String.split(token, "."))
    {:ok, ann} = Client.upgrade(port)
    Client.send_frame(ann, Map.put(Client.hello(Client.challenge(ann), token), "token", token_id))
    {:frame, %{"type" => "welcome"}} = Client.recv(ann)

    assert %{"result" => %{"value" => "1"}} = req(ann, "crm.ping", %{"value" => 1})
    assert %{"error" => %{"code" => "bad_params"}} = req(ann, "crm.ping", %{"value" => 0})
    assert %{"error" => %{"code" => "forbidden"}} = req(ann, "crm.admin")
    assert %{"ok" => true} = req(owner, "crm.admin")

    %{"result" => session} =
      req(ann, "start", %{"cwd" => context.tmp_dir, "model" => "fake/echo"})

    for op <- ~w(crm.read crm.write) do
      assert %{"ok" => true} = req(ann, op, session)
      assert %{"error" => %{"code" => "session_not_found"}} = req(owner, op, session)
    end

    assert %{"ok" => true} = req(ann, "stop", session)
    assert %{"ok" => true} = req(ann, "crm.write", session)
    assert [] = Helyx.Sessions.list_live(core)
    :ok = Hub.revoke_token(hub, token_id)
    Client.send_request(ann, "revoked", "crm.ping", %{})
    assert {:close, 4403} = Client.until_close(ann)
  end

  test "start passes the effective directory to both the session and Hub", context do
    %{owner: owner, core: core} = serve(context)
    params = %{"cwd" => File.cwd!(), "model" => "fake/echo", "account" => 7}

    assert %{"result" => %{"session" => id, "account" => "7"} = reply} =
             req(owner, "start", params)

    assert map_size(reply) == 2
    assert_directory(owner, core, id, context.tmp_dir)
  end

  defp assert_directory(owner, core, id, cwd) do
    assert [%{id: ^id, cwd: ^cwd}] = Helyx.Sessions.list_live(core)

    assert %{"result" => %{"record" => %{"cwd" => ^cwd}}} =
             req(owner, "hub.records.get", %{"session" => id})
  end

  test "a failed start retains its worktree and releases the only place for a subdirectory start",
       context do
    %{owner: owner, core: core} = serve(context)
    previous = Application.get_env(:helyx_plugins, :worktree_root)
    Application.put_env(:helyx_plugins, :worktree_root, Path.join(context.tmp_dir, "trees"))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:helyx_plugins, :worktree_root, previous),
        else: Application.delete_env(:helyx_plugins, :worktree_root)
    end)

    repo = Path.join(context.tmp_dir, "repo")
    cwd = Path.join(repo, "nested")
    File.mkdir_p!(cwd)
    File.write!(Path.join(cwd, "file"), "content")

    for args <- [["init"], ["add", "."], ["commit", "-m", "init"]] do
      {_, 0} =
        System.cmd("git", ["-c", "user.email=t@t", "-c", "user.name=t" | args],
          cd: repo,
          stderr_to_stdout: true
        )
    end

    assert %{"error" => %{"code" => "unknown_provider"}} =
             req(owner, "start", %{
               "cwd" => cwd,
               "model" => "missing/echo",
               "worktree" => %{"branch" => "retained"}
             })

    {:ok, trees} = Helyx.Worktree.list(repo, hold: false)
    assert Enum.any?(trees, &(&1.branch == "helyx/retained"))

    assert %{"result" => %{"session" => id, "worktree" => %{"path" => root}}} =
             req(owner, "start", %{
               "cwd" => cwd,
               "model" => "fake/echo",
               "worktree" => %{"branch" => "ready"}
             })

    assert_directory(owner, core, id, Path.join(root, "nested"))
  end
end
