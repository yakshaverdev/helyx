defmodule Helyx.Transport.ExtraOpsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Helyx.Hub
  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir
  @token "ExponentPushToken[abcdefgh]"

  # A synthesizer that sends its text and options to the test.
  defmodule Speaker do
    @moduledoc false
    @behaviour Helyx.Voice.Synthesizer

    @impl true
    def synthesize(text, opts) do
      send(opts[:test], {:synthesize, text, opts})
      if opts[:fail], do: {:error, :boom}, else: {:ok, %{audio: <<0, 1, 2>>, mime: "audio/mpeg"}}
    end
  end

  defp ws_port(context, opts) do
    ws = start_supervised!({WebSocket, [core: context.core, port: 0] ++ opts}, id: make_ref())
    WebSocket.port(ws)
  end

  defp serve(context, opts), do: Client.open(ws_port(context, opts))
  defp req(socket, op, params), do: Client.request(socket, "r", op, params)
  defp code(%{"ok" => false, "error" => %{"code" => code}}), do: code

  defp serve_voice(voice_opts) do
    core = :"voice_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core, name: core, plugins: [Fake], plugin_config: %{voice: voice_opts}},
      id: core
    )

    ws = start_supervised!({WebSocket, core: core, port: 0}, id: {:ws, core})
    Client.open(WebSocket.port(ws))
  end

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

    test "through a Hub authority, only the default owner manages devices", context do
      tok = "the server token"
      hub_opts = [core: context.core, default_owner: "owner", server_token: fn -> tok end]
      hub = start_supervised!({Hub, hub_opts}, id: :hub)
      {:ok, %{id: ann}} = Hub.add_user(hub, "ann")
      {:ok, token} = Hub.create_token(hub, ann, "phone")

      port = ws_port(context, authority: Hub.authority(hub), push: context.push)
      {:ok, user} = Client.upgrade(port)
      token_id = hd(String.split(token, "."))
      hello = Map.put(Client.hello(Client.challenge(user), token), "token", token_id)
      Client.send_frame(user, hello)
      {:frame, %{"type" => "welcome"}} = Client.recv(user)

      # A device gets the alerts of every user, so a user token may not register one.
      params = %{"device_id" => "phone", "token" => @token}
      assert code(req(user, "push.register", params)) == "forbidden"
      assert code(req(user, "push.unregister", %{"device_id" => "phone"})) == "forbidden"
      assert Helyx.Push.list(context.push) == []
      :gen_tcp.close(user)

      owner = Client.open(port, tok)
      assert %{"ok" => true} = req(owner, "push.register", params)
      assert [%{device_id: "phone"}] = Helyx.Push.list(context.push)
      :gen_tcp.close(owner)
    end
  end

  describe "voice.synthesize" do
    test "synthesizes base64 audio, enforces bounds, and maps failures" do
      socket = serve_voice(synthesizer: Speaker, test: self(), voice: "alloy")
      synth = &req(socket, "voice.synthesize", &1)

      assert %{"ok" => true, "result" => %{"audio" => audio, "mime_type" => "audio/mpeg"}} =
               synth.(%{"text" => "hello", "format" => "mp3"})

      assert Base.decode64!(audio) == <<0, 1, 2>>
      assert_received {:synthesize, "hello", opts}
      assert opts[:voice] == "alloy" and opts[:format] == "mp3"

      assert %{"ok" => true} = synth.(%{"text" => "hi", "voice" => "nova"})
      assert_received {:synthesize, "hi", opts}
      assert opts[:voice] == "nova"

      max = Helyx.Voice.max_speech_bytes()
      assert %{"ok" => true} = synth.(%{"text" => String.duplicate("a", max)})

      for bad <- [
            %{"text" => String.duplicate("a", max + 1)},
            %{"text" => ""},
            %{"text" => "hi", "voice" => "../x y"},
            %{"text" => "hi", "format" => String.duplicate("m", 65)},
            %{"voice" => "nova"}
          ] do
        assert code(synth.(bad)) == "bad_params"
      end

      assert Helyx.Voice.synthesize(String.duplicate("a", max + 1), synthesizer: Speaker) ==
               {:error, :text_too_large}

      :gen_tcp.close(socket)

      unavail = serve_voice(transcriber: Speaker)
      assert code(req(unavail, "voice.synthesize", %{"text" => "hi"})) == "unavailable"
      :gen_tcp.close(unavail)

      failing = serve_voice(synthesizer: Speaker, test: self(), fail: true)

      log =
        capture_log(fn ->
          assert code(req(failing, "voice.synthesize", %{"text" => "hi"})) == "failed"
        end)

      assert log =~ "voice.synthesize failed"
      :gen_tcp.close(failing)
    end
  end
end
