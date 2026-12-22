defmodule Helyx.Transport.WebSocketVoiceTest do
  # The `voice.transcribe` op. Not async: mutates the `:voice` application env.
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

  defp code(%{"ok" => false, "error" => %{"code" => code}}), do: code

  test "voice.transcribe passes wire options, validates bounds, and maps failures" do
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
    ws = start_supervised!({WebSocket, core: core, port: 0})
    socket = Client.open(WebSocket.port(ws))
    req = &Client.request(socket, "r", "voice.transcribe", &1)

    params = %{
      "audio" => Base.encode64("pcm"),
      "mime" => "audio/webm;codecs=opus",
      "language" => "en"
    }

    assert %{"ok" => true, "result" => %{"text" => "hello"}} = req.(params)
    assert_received {:transcribe, "pcm", opts}
    assert opts[:language] == "en"
    assert opts[:filename] == "audio.webm" and opts[:format] == "webm"
    refute Keyword.has_key?(opts, :core)

    for audio <- ["not base64!", ""] do
      assert code(req.(%{"audio" => audio})) == "bad_params"
    end

    # Frames over the wire size limit are checked directly before base64 decode.
    max = div(Helyx.Voice.max_audio_bytes() + 2, 3) * 4
    check = &Ops.check(:core, "voice.transcribe", %{"audio" => String.duplicate("A", &1)})
    assert {:ok, _call} = check.(max)
    assert check.(max + 4) == :bad_params

    Application.put_env(:helyx_plugins, :voice, transcriber: Echo, test: self(), fail: true)
    log = capture_log(fn -> assert code(req.(%{"audio" => "AAAA"})) == "failed" end)
    assert log =~ "voice.transcribe failed"
    :gen_tcp.close(socket)
  end
end
