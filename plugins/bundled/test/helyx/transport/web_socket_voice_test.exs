defmodule Helyx.Transport.WebSocketVoiceTest do
  # The `voice.transcribe` op. Not async: each test sets the application env
  # `:voice`.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket
  alias Helyx.Transport.WebSocket.Ops

  # A transcriber that sends its audio and options to the test.
  defmodule Echo do
    @moduledoc false
    @behaviour Helyx.Voice.Transcriber

    @impl true
    def transcribe(audio, opts) do
      send(opts[:test], {:transcribe, audio, opts})
      if opts[:fail], do: {:error, :boom}, else: {:ok, "hello"}
    end
  end

  setup do
    previous = Application.fetch_env(:helyx_plugins, :voice)
    Application.put_env(:helyx_plugins, :voice, transcriber: Echo, test: self(), language: "de")

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:helyx_plugins, :voice, value)
        :error -> Application.delete_env(:helyx_plugins, :voice)
      end
    end)

    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake]})
    transport = start_supervised!({WebSocket, core: core, port: 0})
    %{socket: Client.open(WebSocket.port(transport))}
  end

  test "the audio goes to the transcriber with the server options and the wire options",
       %{socket: socket} do
    params = %{
      "audio" => Base.encode64("pcm"),
      "mime" => "audio/webm;codecs=opus",
      "language" => "en"
    }

    assert %{"ok" => true, "result" => %{"text" => "hello"}} =
             Client.request(socket, "1", "voice.transcribe", params)

    assert_received {:transcribe, "pcm", opts}
    assert opts[:language] == "en"
    assert opts[:filename] == "audio.webm" and opts[:format] == "webm"
    refute Keyword.has_key?(opts, :core)
  end

  test "bad base64, empty audio, and a failed transcriber", %{socket: socket} do
    assert %{"ok" => false, "error" => %{"code" => "bad_params"}} =
             Client.request(socket, "1", "voice.transcribe", %{"audio" => "not base64!"})

    assert %{"ok" => false, "error" => %{"code" => "bad_params"}} =
             Client.request(socket, "2", "voice.transcribe", %{"audio" => ""})

    Application.put_env(:helyx_plugins, :voice, transcriber: Echo, test: self(), fail: true)

    log =
      capture_log(fn ->
        assert %{"ok" => false, "error" => %{"code" => "failed"}} =
                 Client.request(socket, "3", "voice.transcribe", %{"audio" => "AAAA"})
      end)

    assert log =~ "voice.transcribe failed"
  end

  # Such a frame is over the request size of the wire, so the check runs here directly.
  test "audio whose base64 is over the bound is refused before the decode" do
    max = div(Helyx.Voice.max_audio_bytes() + 2, 3) * 4

    assert {:ok, _call} =
             Ops.check(:core, "voice.transcribe", %{"audio" => String.duplicate("A", max)})

    assert Ops.check(:core, "voice.transcribe", %{"audio" => String.duplicate("A", max + 4)}) ==
             :bad_params
  end
end
