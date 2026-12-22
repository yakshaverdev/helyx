defmodule Helyx.Transport.WebSocketOutputLimitTest do
  # Wire switches that cannot apply `:max_output_tokens` answer `failed` and keep the model.
  use ExUnit.Case, async: true

  alias Helyx.Session
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket
  alias Helyx.Transport.WebSocket.{Ops, Outbound}

  @moduletag :tmp_dir

  defmodule Limited do
    @moduledoc false
    use Helyx.Provider.OpenAI, id: "limited", base_url: "http://localhost:11434/v1"
  end

  test "a switch refused by output limit answers failed and keeps the model", %{tmp_dir: dir} do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Limited, Helyx.Provider.Fake]})
    ws = start_supervised!({WebSocket, core: core, port: 0})
    socket = Client.open(WebSocket.port(ws))

    {:ok, session} = Session.start(core, model: "limited/m", cwd: dir, max_output_tokens: 5)
    set = &Client.request(socket, "r", "set_model", %{"session" => session.id, "model" => &1})

    assert %{"ok" => false, "error" => %{"code" => "failed"}} = set.("fake/echo")

    # Ops.run must map the error rather than crash (worker exits also reply `failed`).
    assert Ops.run(fn -> Session.set_model(session, "fake/echo") end) == Outbound.error("failed")

    {:ok, snapshot, _ref} = Session.subscribe(session)
    assert snapshot.model == "limited/m"
    assert %{"ok" => true} = set.("limited/n")
    :gen_tcp.close(socket)
  end
end
