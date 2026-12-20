defmodule Helyx.Transport.ExtraOpsTest do
  # The wire ops `push.register`, `push.unregister`, `voice.synthesize`,
  # `files.tree`, and `files.read`. Not async: the voice tests set the
  # application env `:voice`.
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
           core: context.core,
           port: 0,
           authority: Hub.authority(hub),
           push: context.push,
           coding: true},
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

      root = Path.join(context.dir, "files")
      File.mkdir_p!(root)
      File.write!(Path.join(root, "a.txt"), "a")

      assert %{"ok" => true, "result" => %{"content" => "a"}} =
               Client.request(socket, "2", "files.read", %{"cwd" => root, "path" => "a.txt"})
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

  describe "files.tree and files.read" do
    # The tmp dir of a test is inside this repository: the walk needs a root outside any.
    setup context do
      root = Path.join(System.tmp_dir!(), "helyx-ops-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(root) end)

      for {path, data} <- [
            {"b.txt", "bee\n"},
            {"src/a.ex", "defmodule A, do: nil\n"},
            {"src/u.txt", "aéé"},
            {"node_modules/x.js", "x"}
          ] do
        File.mkdir_p!(Path.dirname(Path.join(root, path)))
        File.write!(Path.join(root, path), data)
      end

      File.write!(Path.join(context.dir, "secret.txt"), "secret")
      File.ln_s!(Path.join(context.dir, "secret.txt"), Path.join(root, "link"))
      %{root: root, socket: serve(context, coding: true)}
    end

    test "files.tree lists the files under the folder", %{root: root, socket: socket} do
      assert %{"ok" => true, "result" => %{"entries" => entries, "truncated" => false}} =
               Client.request(socket, "1", "files.tree", %{"cwd" => root})

      assert Enum.map(entries, & &1["path"]) == ~w(b.txt link src/a.ex src/u.txt)
      assert %{"path" => "b.txt", "type" => "file", "size" => 4} = hd(entries)

      assert %{"result" => %{"entries" => [_], "truncated" => true}} =
               Client.request(socket, "2", "files.tree", %{"cwd" => root, "max_entries" => 1})

      assert %{"result" => %{"entries" => [%{"path" => "src/a.ex"}, _]}} =
               Client.request(socket, "3", "files.tree", %{"cwd" => root, "prefix" => "src"})

      assert code(Client.request(socket, "4", "files.tree", %{"cwd" => root, "prefix" => "../"})) ==
               "bad_params"

      assert code(Client.request(socket, "5", "files.tree", %{"cwd" => "relative/dir"})) ==
               "invalid_cwd"

      assert code(Client.request(socket, "6", "files.tree", %{"cwd" => root <> "/missing"})) ==
               "invalid_cwd"

      assert code(Client.request(socket, "7", "files.tree", %{})) == "bad_params"
    end

    test "files.read reads a file, with an offset and a limit", %{root: root, socket: socket} do
      assert %{
               "ok" => true,
               "result" => %{
                 "path" => "b.txt",
                 "content" => "bee\n",
                 "binary" => false,
                 "size" => 4,
                 "truncated" => false
               }
             } = Client.request(socket, "1", "files.read", %{"cwd" => root, "path" => "b.txt"})

      read = &Client.request(socket, "r", "files.read", Map.merge(%{"cwd" => root}, &1))

      assert %{"result" => %{"content" => "be", "truncated" => true}} =
               read.(%{"path" => "b.txt", "limit" => 2})

      assert %{"result" => %{"content" => "e\n", "truncated" => false}} =
               read.(%{"path" => "b.txt", "offset" => 2})

      # "aéé": an offset inside the first "é" starts at the next character.
      assert %{"result" => %{"content" => "é", "truncated" => false}} =
               read.(%{"path" => "src/u.txt", "offset" => 2})

      assert %{"result" => %{"content" => "", "truncated" => false}} =
               read.(%{"path" => "b.txt", "offset" => 99})
    end

    test "files.read refuses paths that leave the folder", %{root: root, socket: socket} do
      for {path, n} <- Enum.with_index(["../secret.txt", "src/../../x", "/etc/passwd", "link"]) do
        reply = Client.request(socket, "#{n}", "files.read", %{"cwd" => root, "path" => path})
        assert code(reply) == "bad_params", path
        assert reply["error"]["text"] =~ "leaves the folder"
      end

      missing = %{"cwd" => root, "path" => "nope.txt"}
      assert code(Client.request(socket, "m", "files.read", missing)) == "not_found"

      dir = %{"cwd" => root, "path" => "src"}
      assert code(Client.request(socket, "d", "files.read", dir)) == "not_found"

      bad = %{"cwd" => root, "path" => "b.txt", "offset" => "x"}
      assert code(Client.request(socket, "x", "files.read", bad)) == "bad_params"
    end
  end
end
