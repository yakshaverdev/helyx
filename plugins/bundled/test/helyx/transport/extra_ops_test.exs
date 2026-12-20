defmodule Helyx.Transport.ExtraOpsTest do
  # The voice tests set the application env `:voice`.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Helyx.Hub
  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir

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

  setup %{tmp_dir: dir} do
    previous = Application.fetch_env(:helyx_plugins, :voice)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:helyx_plugins, :voice, value)
        :error -> Application.delete_env(:helyx_plugins, :voice)
      end
    end)

    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake]})
    push_dir = Path.join(dir, "push")
    File.mkdir_p!(push_dir)
    push = start_supervised!({Helyx.Push, dir: push_dir})
    %{core: core, push: push, dir: dir}
  end

  defp serve(context, opts) do
    transport =
      start_supervised!({WebSocket, [core: context.core, port: 0] ++ opts},
        id: make_ref()
      )

    Client.open(WebSocket.port(transport))
  end

  defp code(%{"ok" => false, "error" => %{"code" => code}}), do: code

  @token "ExponentPushToken[abcdefgh]"

  describe "push.register and push.unregister" do
    test "with :push, a device registers and unregisters", context do
      socket = serve(context, push: context.push)
      params = %{"device_id" => "phone", "token" => @token, "platform" => "ios"}

      assert %{"ok" => true, "result" => %{}} =
               Client.request(socket, "1", "push.register", params)

      assert [%{device_id: "phone", platform: "ios"}] = Helyx.Push.list(context.push)

      assert %{"ok" => true} =
               Client.request(socket, "2", "push.unregister", %{"device_id" => "phone"})

      assert Helyx.Push.list(context.push) == []
    end

    test "bad params: a bad token, a bad platform, a missing or unknown key", context do
      socket = serve(context, push: context.push)

      for {params, n} <-
            Enum.with_index([
              %{"device_id" => "phone", "token" => "not a token"},
              %{"device_id" => "phone", "token" => @token, "platform" => "palm"},
              %{"device_id" => "phone"},
              %{"device_id" => "phone", "token" => @token, "extra" => 1},
              %{"device_id" => 7, "token" => @token}
            ]) do
        reply = Client.request(socket, "#{n}", "push.register", params)
        assert code(reply) == "bad_params", inspect(params)
      end

      assert code(Client.request(socket, "u", "push.unregister", %{})) == "bad_params"
      assert Helyx.Push.list(context.push) == []
    end

    test "without :push, the ops answer unavailable", context do
      socket = serve(context, [])
      params = %{"device_id" => "phone", "token" => @token}
      assert code(Client.request(socket, "1", "push.register", params)) == "unavailable"

      assert code(Client.request(socket, "2", "push.unregister", %{"device_id" => "phone"})) ==
               "unavailable"
    end

    test "through a Hub authority, only the default owner registers a device", context do
      server_token = "the server token"

      hub =
        start_supervised!(
          Supervisor.child_spec(
            {Hub,
             [core: context.core, default_owner: "owner", server_token: fn -> server_token end]},
            id: :hub
          )
        )

      {:ok, %{id: ann}} = Hub.add_user(hub, "ann")
      {:ok, token} = Hub.create_token(hub, ann, "phone")

      transport =
        start_supervised!(
          {WebSocket,
           core: context.core, port: 0, authority: Hub.authority(hub), push: context.push},
          id: :hub_transport
        )

      port = WebSocket.port(transport)
      {:ok, socket} = Client.upgrade(port)
      nonce = Client.challenge(socket)
      hello = Map.put(Client.hello(nonce, token), "token", hd(String.split(token, ".")))
      Client.send_frame(socket, hello)
      {:frame, %{"type" => "welcome"}} = Client.recv(socket)

      # A device gets the alerts of every user, so a user token may not register one.
      params = %{"device_id" => "phone", "token" => @token}
      assert code(Client.request(socket, "1", "push.register", params)) == "forbidden"
      unregister = %{"device_id" => "phone"}
      assert code(Client.request(socket, "u", "push.unregister", unregister)) == "forbidden"
      assert Helyx.Push.list(context.push) == []

      owner = Client.open(port, server_token)
      assert %{"ok" => true} = Client.request(owner, "1", "push.register", params)
      assert [%{device_id: "phone"}] = Helyx.Push.list(context.push)
    end
  end

  describe "voice.synthesize" do
    test "the text goes to the synthesizer, and the audio comes back in base64", context do
      Application.put_env(:helyx_plugins, :voice,
        synthesizer: Speaker,
        test: self(),
        voice: "alloy"
      )

      socket = serve(context, [])

      assert %{"ok" => true, "result" => %{"audio" => audio, "mime_type" => "audio/mpeg"}} =
               Client.request(socket, "1", "voice.synthesize", %{
                 "text" => "hello",
                 "format" => "mp3"
               })

      assert Base.decode64!(audio) == <<0, 1, 2>>
      assert_received {:synthesize, "hello", opts}
      assert opts[:voice] == "alloy" and opts[:format] == "mp3"

      Client.request(socket, "2", "voice.synthesize", %{"text" => "hi", "voice" => "nova"})
      assert_received {:synthesize, "hi", opts}
      assert opts[:voice] == "nova"
    end

    test "the text is bounded, and bad names are refused", context do
      Application.put_env(:helyx_plugins, :voice, synthesizer: Speaker, test: self())
      socket = serve(context, [])
      max = Helyx.Voice.max_speech_bytes()

      assert %{"ok" => true} =
               Client.request(socket, "1", "voice.synthesize", %{
                 "text" => String.duplicate("a", max)
               })

      for {params, n} <-
            Enum.with_index([
              %{"text" => String.duplicate("a", max + 1)},
              %{"text" => ""},
              %{"text" => "hi", "voice" => "../x y"},
              %{"text" => "hi", "format" => String.duplicate("m", 65)},
              %{"voice" => "nova"}
            ]) do
        assert code(Client.request(socket, "b#{n}", "voice.synthesize", params)) ==
                 "bad_params"
      end

      assert Helyx.Voice.synthesize(String.duplicate("a", max + 1), synthesizer: Speaker) ==
               {:error, :text_too_large}
    end

    test "no synthesizer answers unavailable; a failed one answers failed", context do
      Application.put_env(:helyx_plugins, :voice, transcriber: Speaker)
      socket = serve(context, [])

      assert code(Client.request(socket, "1", "voice.synthesize", %{"text" => "hi"})) ==
               "unavailable"

      Application.put_env(:helyx_plugins, :voice, synthesizer: Speaker, test: self(), fail: true)

      log =
        capture_log(fn ->
          assert code(Client.request(socket, "2", "voice.synthesize", %{"text" => "hi"})) ==
                   "failed"
        end)

      assert log =~ "voice.synthesize failed"
    end
  end
end
