defmodule Helyx.Transport.WebSocketVoiceTest do
  use ExUnit.Case, async: true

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

  defp open_voice(voice_opts) do
    core = :"core_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core, name: core, plugins: [Fake], plugin_config: %{voice: voice_opts}},
      id: core
    )

    ws = start_supervised!({WebSocket, core: core, port: 0}, id: {:ws, core})
    Client.open(WebSocket.port(ws))
  end

  test "voice.transcribe passes wire options, validates bounds, and maps failures" do
    socket = open_voice(transcriber: Echo, test: self(), language: "de")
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
    :gen_tcp.close(socket)

    fail_socket = open_voice(transcriber: Echo, test: self(), fail: true)

    log =
      capture_log(fn ->
        assert code(Client.request(fail_socket, "r", "voice.transcribe", %{"audio" => "AAAA"})) ==
                 "failed"
      end)

    assert log =~ "voice.transcribe failed"
    :gen_tcp.close(fail_socket)
  end
end
