defmodule Helyx.PluginConfigTest do
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]

  alias Helyx.{Core, Message, Sandbox, Session}
  alias Helyx.Hook.Approval
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.{Fake, OpenAI}
  alias Helyx.Test.WireClient
  alias Helyx.Tool.{Bash, Write}
  alias Helyx.Transport.WebSocket

  defmodule FakeTranscriber do
    @moduledoc false
    @behaviour Helyx.Voice.Transcriber
    @impl true
    def transcribe(_audio, _opts), do: {:ok, "from per-core voice"}
  end

  # A provider implementing only `ids/1` and no `status` callback.
  defmodule IdsOnlyProvider do
    @moduledoc false
    @behaviour Helyx.Provider
    @impl true
    def ids(config), do: Map.get(config, :custom_ids, ["custom"])
    @impl true
    def init(_model, _tools, _opts), do: {:ok, %{}}
    @impl true
    def request(_req, from, state), do: {:ok, [{:reply, from, :ok}], state}
    @impl true
    def info(_msg, state), do: {:ok, [], state}
  end

  @tag :tmp_dir
  test "concurrent Cores isolate approval, repo_root, sandbox, OpenAI, and voice",
       %{tmp_dir: dir} do
    repo_a = Path.join(dir, "repo_a")
    repo_b = Path.join(dir, "repo_b")
    for p <- [repo_a, repo_b], do: File.mkdir_p!(p)

    core_a = :"core_iso_a_#{System.unique_integer([:positive])}"
    core_b = :"core_iso_b_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Core,
       name: core_a,
       plugins: [Fake, OpenAI, IdsOnlyProvider, Approval, Write, Bash],
       plugin_config: %{
         approval_hook: [default: :allow, repo_root: repo_a, limit_ms: 4_000],
         bash_sandbox: :off,
         openai_endpoints: [[id: "local_a", base_url: "http://127.0.0.1:1/v1"]],
         custom_ids: ["dyn_a"],
         voice: [transcriber: FakeTranscriber]
       }},
      id: core_a
    )

    start_supervised!(
      {Core,
       name: core_b,
       plugins: [Fake, OpenAI, IdsOnlyProvider, Approval, Write, Bash],
       plugin_config: %{
         approval_hook: [default: :allow, repo_root: repo_b, limit_ms: 8_000],
         bash_sandbox: [enabled: true, required: true],
         openai_endpoints: [[id: "local_b", base_url: "http://127.0.0.1:2/v1"]],
         custom_ids: ["dyn_b"],
         voice: nil
       }},
      id: core_b
    )

    # Registration-time provider IDs and hook limits respect plugin_config.
    assert Helyx.Provider.find(core_a, "local_a") == {:ok, OpenAI}
    assert Helyx.Provider.find(core_a, "local_b") == {:error, {:unknown_provider, "local_b"}}
    assert Helyx.Provider.find(core_b, "local_b") == {:ok, OpenAI}
    assert Core.hooks(core_a) == %{before_tool: [{Approval, 4_000}]}
    assert Core.hooks(core_b) == %{before_tool: [{Approval, 8_000}]}

    # Sandbox policy resolves per Core (Core A disabled, Core B required).
    refute Sandbox.active?(core_a)
    assert Sandbox.active?(core_b) == Sandbox.available?()
    assert Sandbox.wrap(["echo", "ok"], repo_a, core: core_a) == {:ok, ["echo", "ok"]}

    case Sandbox.wrap(["echo", "ok"], repo_b, core: core_b) do
      {:ok, wrapped} -> assert wrapped != ["echo", "ok"]
      {:error, reason} -> assert reason =~ "sandbox"
    end

    # repo_root edit guard + bash_sandbox containment stay isolated per Core.
    calls_a = [
      %ToolCall{
        id: "wa",
        name: "write",
        arguments: %{"path" => Path.join(repo_a, "ok.txt"), "content" => "a"}
      },
      %ToolCall{
        id: "wb",
        name: "write",
        arguments: %{"path" => Path.join(repo_b, "bad.txt"), "content" => "x"}
      },
      %ToolCall{id: "sh", name: "bash", arguments: %{"command" => "echo hi"}}
    ]

    calls_b = [
      %ToolCall{
        id: "wb",
        name: "write",
        arguments: %{"path" => Path.join(repo_b, "ok.txt"), "content" => "b"}
      },
      %ToolCall{
        id: "wa",
        name: "write",
        arguments: %{"path" => Path.join(repo_a, "bad.txt"), "content" => "x"}
      }
    ]

    :ok = Fake.script(core_a, "m", [calls_a, ["done"]])
    :ok = Fake.script(core_b, "m", [calls_b, ["done"]])

    {:ok, sa} = Session.start(core_a, model: "fake/m", cwd: repo_a)
    {:ok, sb} = Session.start(core_b, model: "fake/m", cwd: repo_b)
    {:ok, _, _} = Session.subscribe(sa)
    {:ok, _, _} = Session.subscribe(sb)

    :ok = Session.prompt(sa, "run A")
    res_a = tool_results(collect_until(:turn_end))
    refute res_a["wa"].is_error
    assert res_a["wb"].is_error and Message.text(res_a["wb"]) =~ "outside the product repository"

    # Core A has bash_sandbox: :off + repo_root + default: :allow -> falls back to :ask (no client -> denied).
    assert res_a["sh"].is_error and Message.text(res_a["sh"]) =~ "no user can approve"
    refute File.exists?(Path.join(repo_b, "bad.txt"))

    :ok = Session.prompt(sb, "run B")
    res_b = tool_results(collect_until(:turn_end))
    refute res_b["wb"].is_error
    assert res_b["wa"].is_error and Message.text(res_b["wa"]) =~ "outside the product repository"
    refute File.exists?(Path.join(repo_a, "bad.txt"))

    # WebSocket welcome.extensions, providers.list (including ids/1-only), and voice: nil stay isolated.
    {:ok, ws_a} =
      start_supervised({WebSocket, core: core_a, ip: {127, 0, 0, 1}, port: 0, token: "t"},
        id: :ws_a
      )

    {:ok, ws_b} =
      start_supervised({WebSocket, core: core_b, ip: {127, 0, 0, 1}, port: 0, token: "t"},
        id: :ws_b
      )

    {sock_a, welcome_a} = open_with_welcome(WebSocket.port(ws_a), "t")
    {sock_b, welcome_b} = open_with_welcome(WebSocket.port(ws_b), "t")
    assert welcome_a["extensions"] == ["voice"]
    refute Map.has_key?(welcome_b, "extensions")

    assert %{"ok" => true, "result" => %{"providers" => provs_a}} =
             WireClient.request(sock_a, "p1", "providers.list", %{})

    assert %{"ok" => true, "result" => %{"providers" => provs_b}} =
             WireClient.request(sock_b, "p2", "providers.list", %{})

    assert Enum.map(provs_a, & &1["id"]) == ["fake", "local_a", "dyn_a"]
    assert Enum.map(provs_b, & &1["id"]) == ["fake", "local_b", "dyn_b"]

    assert %{"ok" => true, "result" => %{"text" => "from per-core voice"}} =
             WireClient.request(sock_a, "v1", "voice.transcribe", %{"audio" => Base.encode64("x")})

    # Explicit `voice: nil` cleanly reports unavailable for both voice ops (never crashes).
    assert %{"ok" => false, "error" => %{"code" => "unavailable"}} =
             WireClient.request(sock_b, "v2", "voice.transcribe", %{"audio" => Base.encode64("x")})

    assert %{"ok" => false, "error" => %{"code" => "unavailable"}} =
             WireClient.request(sock_b, "v3", "voice.synthesize", %{"text" => "hi"})

    # Fail-closed: if PluginState is down, PluginConfig raises instead of falling back to global env.
    :ok = Supervisor.terminate_child(core_b, Helyx.Core.PluginState)
    assert_raise ArgumentError, fn -> Helyx.PluginConfig.get(core_b, :bash_sandbox, :auto) end
  end

  defp tool_results(events) do
    events |> of_type(:tool_execution_end) |> Map.new(&{&1.message.tool_call_id, &1.message})
  end

  defp open_with_welcome(port, token) do
    {:ok, socket} = WireClient.upgrade(port)
    challenge = WireClient.challenge(socket)
    WireClient.send_frame(socket, WireClient.hello(challenge, token))
    {:frame, %{"type" => "welcome"} = welcome} = WireClient.recv(socket)
    {socket, welcome}
  end
end
