defmodule Helyx.Transport.ExtraOpsTest do
  use ExUnit.Case, async: true

  alias Helyx.Hub
  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir
  @token "ExponentPushToken[abcdefgh]"

  defmodule DenyOperator do
    @behaviour WebSocket.Authority
    def hello(_, _), do: {:ok, :caller}
    def access(_, _, :operator, _), do: {:error, "forbidden"}
    def access(_, _, _, _), do: :ok
    def check(_, _, "push." <> _, _), do: {:error, "forbidden"}
    def check(_, _, _, params), do: {:ok, params}
    def run(_, _, _, _), do: {:error, "unknown_op", "unknown operation"}
    def result(_, _, _, _, res), do: {:ok, res}
    def release(_, _, _, _), do: :ok
  end

  defp ws_port(context, opts) do
    ws = start_supervised!({WebSocket, [core: context.core, port: 0] ++ opts}, id: make_ref())
    WebSocket.port(ws)
  end

  defp serve(context, opts), do: Client.open(ws_port(context, opts))
  defp req(socket, op, params), do: Client.request(socket, "r", op, params)
  defp code(%{"ok" => false, "error" => %{"code" => code}}), do: code

  describe "push.register and push.unregister" do
    setup %{tmp_dir: dir} do
      data = Path.join(dir, "data")
      File.mkdir_p!(data)
      File.chmod!(data, 0o700)
      core = :"core_#{System.unique_integer([:positive])}"
      start_supervised!({Helyx.Core, name: core, plugins: [Fake], sessions_dir: data})
      push_dir = Path.join(dir, "push")
      File.mkdir_p!(push_dir)
      %{core: core, push: start_supervised!({Helyx.Push, dir: push_dir})}
    end

    test "registers, unregisters, validates params, and requires :push", context do
      socket = serve(context, push: context.push)
      params = %{"device_id" => "phone", "token" => @token, "platform" => "ios"}

      assert %{"ok" => true, "result" => result} = req(socket, "push.register", params)
      assert result == %{}
      assert [%{device_id: "phone", platform: "ios"}] = Helyx.Push.list(context.push)

      assert %{"ok" => true} = req(socket, "push.unregister", %{"device_id" => "phone"})
      assert Helyx.Push.list(context.push) == []

      for bad <- [
            %{"device_id" => "phone", "token" => "not a token"},
            %{"device_id" => "phone", "token" => @token, "platform" => "palm"},
            %{"device_id" => "phone"},
            %{"device_id" => "phone", "token" => @token, "extra" => 1},
            %{"device_id" => 7, "token" => @token}
          ] do
        assert code(req(socket, "push.register", bad)) == "bad_params", inspect(bad)
      end

      assert code(req(socket, "push.unregister", %{})) == "bad_params"
      assert Helyx.Push.list(context.push) == []
      :gen_tcp.close(socket)

      no_push = serve(context, [])
      reg = %{"device_id" => "phone", "token" => @token}
      assert code(req(no_push, "push.register", reg)) == "unavailable"
      assert code(req(no_push, "push.unregister", %{"device_id" => "phone"})) == "unavailable"
      :gen_tcp.close(no_push)
    end

    test "through a Hub authority the owner manages devices; non-operator authorities are refused",
         context do
      tok = "the server token"
      hub_opts = [core: context.core, server_token: fn -> tok end]
      hub = start_supervised!({Hub, hub_opts}, id: :hub)
      params = %{"device_id" => "phone", "token" => @token}

      deny_port = ws_port(context, authority: {DenyOperator, nil}, push: context.push)
      denied = Client.open(deny_port)
      assert code(req(denied, "push.register", params)) == "forbidden"
      assert code(req(denied, "push.unregister", %{"device_id" => "phone"})) == "forbidden"
      assert Helyx.Push.list(context.push) == []
      :gen_tcp.close(denied)

      port = ws_port(context, authority: Hub.authority(hub), push: context.push)
      owner = Client.open(port, tok)
      assert %{"ok" => true} = req(owner, "push.register", params)
      assert [%{device_id: "phone"}] = Helyx.Push.list(context.push)
      :gen_tcp.close(owner)
    end
  end
end
