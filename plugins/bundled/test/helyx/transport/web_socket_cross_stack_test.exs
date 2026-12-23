defmodule Helyx.Transport.WebSocketCrossStackTest do
  # The Rust client kit against a live Elixir server: a real `Helyx.Core`,
  # `Helyx.Hub`, and `Helyx.Transport.WebSocket` with a real extension. The
  # Rust side is `clients/rust/net/tests/live.rs`, which this test runs with
  # `cargo test`. The stub servers of the Rust tests cannot show that the two
  # sides agree; this test can.
  use ExUnit.Case, async: false

  alias Helyx.Hub
  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir
  @token "cross stack token"
  @rust Path.expand("../../../../../clients/rust", __DIR__)

  defmodule Todo do
    @moduledoc false
    @behaviour WebSocket.Extension

    @impl true
    def id, do: "todo"

    @impl true
    def ops(_opts) do
      %{
        "todo.add" => %{
          access: :credential,
          params: %{"title" => {:required, :string}, "tags" => {:optional, :strings}}
        },
        "todo.get" => %{access: :credential, params: %{"id" => {:required, :int}}},
        "todo.clear" => %{access: :operator, params: %{}},
        "todo.slow" => %{access: :credential, params: %{}, deadline: 200}
      }
    end

    @impl true
    def run("todo.add", values, _env, opts) do
      Agent.get_and_update(opts[:store], fn todos ->
        if length(todos) >= opts[:limit] do
          {{:error, "todo.full", "the list holds #{length(todos)} todos"}, todos}
        else
          todo = Map.put(values, "id", length(todos) + 1)
          {{:ok, todo}, todos ++ [todo]}
        end
      end)
    end

    def run("todo.get", %{"id" => id}, _env, opts) do
      case Agent.get(opts[:store], &Enum.find(&1, fn todo -> todo["id"] == id end)) do
        nil -> {:error, "not-found", "no todo #{id}"}
        todo -> {:ok, todo}
      end
    end

    def run("todo.clear", _values, _env, opts), do: Agent.update(opts[:store], fn _ -> [] end)

    # Far past its 200 ms deadline: the server answers `timeout` first.
    def run("todo.slow", _values, _env, _opts) do
      Process.sleep(30_000)
      {:ok, %{"late" => true}}
    end
  end

  setup %{tmp_dir: dir} do
    core = :"cross_stack_#{System.unique_integer([:positive])}"
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)
    start_supervised!({Helyx.Core, name: core, plugins: [Fake], sessions_dir: data}, id: :core)
    store = start_supervised!({Agent, fn -> [] end})

    hub =
      start_supervised!(
        {Hub, core: core, default_owner: "owner", server_token: fn -> @token end},
        id: :hub
      )

    ws =
      start_supervised!(
        {WebSocket,
         core: core,
         port: 0,
         authority: Hub.authority(hub),
         extensions: [{Todo, store: store, limit: 2}]}
      )

    %{hub: hub, port: WebSocket.port(ws), store: store}
  end

  defp req(socket, op, params), do: Client.request(socket, "request", op, params)

  # The Rust client holds only the server token on a local listener, which
  # makes it the operator. The Hub rule for another user is shown from here.
  test "the Hub refuses an operator op of the extension to a user who is not the operator",
       %{hub: hub, port: port, store: store} do
    {:ok, %{id: user}} = Hub.add_user(hub, "ann")
    {:ok, token} = Hub.create_token(hub, user, "phone")
    {:ok, ann} = Client.upgrade(port)
    hello = Client.hello(Client.challenge(ann), token)
    Client.send_frame(ann, Map.put(hello, "token", hd(String.split(token, "."))))
    {:frame, %{"type" => "welcome"}} = Client.recv(ann)

    assert %{"result" => %{"id" => 1, "title" => "milk"}} =
             req(ann, "todo.add", %{"title" => "milk"})

    assert %{"error" => %{"code" => "forbidden"}} = req(ann, "todo.clear", %{})
    assert [%{"id" => 1}] = Agent.get(store, & &1)

    owner = Client.open(port, @token)
    assert %{"ok" => true, "result" => %{}} = req(owner, "todo.clear", %{})
    assert [] = Agent.get(store, & &1)
  end

  # The first build of the Rust crates takes minutes; a later one, seconds.
  @tag :cargo
  @tag timeout: 900_000
  test "the Rust client runs the custom ops of a live extension", %{port: port, store: store} do
    {output, status} =
      System.cmd(
        "cargo",
        ~w(test --locked -p helyx-client-net --test live -- --ignored --test-threads=1),
        cd: @rust,
        env: [{"HELYX_LIVE_PORT", Integer.to_string(port)}, {"HELYX_LIVE_TOKEN", @token}],
        stderr_to_stdout: true
      )

    assert status == 0, output
    # Both tests ran: an `--ignored` filter that matches nothing also exits 0.
    assert output =~ "test result: ok. 2 passed", output
    # What the Rust client left on the server, after its `todo.clear`.
    assert [%{"id" => 1, "title" => "bread"}] = Agent.get(store, & &1)
  end
end
