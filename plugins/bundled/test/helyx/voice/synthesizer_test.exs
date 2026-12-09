defmodule Helyx.Voice.SynthesizerTest do
  use ExUnit.Case, async: true

  alias Helyx.Voice.ModelCache
  alias Helyx.Voice.Synthesizer.{Cloud, Local, System}

  # Writes an executable shell script `name` in `dir` and gives its path.
  defp script(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
    path
  end

  defp verified_model(dir, name) do
    path = Path.join(dir, name)
    File.write!(path, "w")
    :ok = ModelCache.verify(path, Base.encode16(:crypto.hash(:sha256, "w"), case: :lower))
    path
  end

  test "cloud posts the text as JSON and gives the audio" do
    test = self()

    plug = fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      auth = Plug.Conn.get_req_header(conn, "authorization")
      send(test, {:request, conn.request_path, auth, Jason.decode!(body)})

      conn
      |> Plug.Conn.put_resp_content_type("audio/mpeg")
      |> Plug.Conn.send_resp(200, "mp3-bytes")
    end

    opts = [
      base_url: "http://tts.test/v1",
      api_key: "sk-test",
      voice: "nova",
      speed: 1.5,
      req_options: [plug: plug]
    ]

    assert Cloud.synthesize("Hello there", opts) ==
             {:ok, %{audio: "mp3-bytes", mime: "audio/mpeg"}}

    assert_received {:request, "/v1/audio/speech", ["Bearer sk-test"], body}

    assert body == %{
             "model" => "gpt-4o-mini-tts",
             "input" => "Hello there",
             "voice" => "nova",
             "response_format" => "mp3",
             "speed" => 1.5
           }
  end

  test "cloud maps each format to its MIME type and rejects others" do
    plug = fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/octet-stream")
      |> Plug.Conn.send_resp(200, "bytes")
    end

    opts = [api_key: "k", base_url: "http://tts.test", req_options: [plug: plug]]

    for {format, mime} <- [
          {"mp3", "audio/mpeg"},
          {"wav", "audio/wav"},
          {"opus", "audio/ogg"},
          {"aac", "audio/aac"},
          {"flac", "audio/flac"}
        ] do
      assert Cloud.synthesize("hi", [format: format] ++ opts) ==
               {:ok, %{audio: "bytes", mime: mime}}
    end

    assert Cloud.synthesize("hi", [format: "pcm"] ++ opts) ==
             {:error, {:unsupported_format, "pcm"}}
  end

  test "cloud gives an error status with its message, and a transport error" do
    status = fn conn ->
      conn
      |> Plug.Conn.put_status(401)
      |> Req.Test.json(%{"error" => %{"message" => "bad key"}})
    end

    opts = [api_key: "k", base_url: "http://tts.test"]

    assert Cloud.synthesize("hi", [req_options: [plug: status]] ++ opts) ==
             {:error, {:http_status, 401, "bad key"}}

    timeout = &Req.Test.transport_error(&1, :timeout)

    assert {:error, %Req.TransportError{reason: :timeout}} =
             Cloud.synthesize("hi", [req_options: [plug: timeout]] ++ opts)
  end

  @tag :tmp_dir
  test "system runs say with file output, voice, and rate", %{tmp_dir: dir} do
    seen = Path.join(dir, "seen")

    # Arguments: -f <text> -o <out> -v <voice> -r <rate>.
    say =
      script(dir, "say", """
      printf '%s|%s|%s|%s' "$(cat "$2")" "$3" "$6" "$8" > "#{seen}"
      printf 'aiff-bytes' > "$4"
      echo log line
      """)

    assert System.synthesize("Hi Mac", program: say, voice: "Samantha", rate: 180) ==
             {:ok, %{audio: "aiff-bytes", mime: "audio/aiff"}}

    assert File.read!(seen) == "Hi Mac|-o|Samantha|180"
  end

  @tag :tmp_dir
  test "system runs espeak with WAV output and removes its temporary files", %{tmp_dir: dir} do
    seen = Path.join(dir, "seen")

    # Arguments: -f <text> -w <out> -s <rate>.
    espeak =
      script(dir, "espeak-ng", """
      printf '%s|%s|%s|%s' "$(cat "$2")" "$3" "$5" "$6" > "#{seen}"
      echo "$2" >> "#{seen}.paths"; echo "$4" >> "#{seen}.paths"
      echo warning >&2
      printf 'wav-bytes' > "$4"
      """)

    assert System.synthesize("Hi Linux", program: espeak, rate: 150) ==
             {:ok, %{audio: "wav-bytes", mime: "audio/wav"}}

    assert File.read!(seen) == "Hi Linux|-w|-s|150"

    for path <- String.split(File.read!(seen <> ".paths"), "\n", trim: true),
        do: refute(File.exists?(path))
  end

  @tag :tmp_dir
  test "system gives a missing program, a failure, no audio, and a timeout as errors",
       %{tmp_dir: dir} do
    missing = Path.join(dir, "espeak")
    assert System.synthesize("hi", program: missing) == {:error, {:not_found, missing}}

    fail = script(dir, "espeak", "echo bad voice; exit 2\n")
    assert System.synthesize("hi", program: fail) == {:error, {:exit_status, 2, "bad voice\n"}}

    silent = script(dir, "espeak-ng", "exit 0\n")
    assert System.synthesize("hi", program: silent) == {:error, :no_audio}

    slow = script(dir, "say", "sleep 5\n")
    assert System.synthesize("hi", program: slow, timeout_ms: 200) == {:error, :timeout}
  end

  @tag :tmp_dir
  test "local runs the command on the model, a text file, and an output file", %{tmp_dir: dir} do
    verified_model(dir, "voice.onnx")
    seen = Path.join(dir, "seen")

    tts =
      script(dir, "fake-piper", """
      printf '%s|%s' "$(basename "$1")" "$(cat "$2")" > "#{seen}"
      echo "$2 $3" > "#{seen}.paths"
      printf 'pcm-wav' > "$3"
      """)

    opts = [
      command: [tts, "{model}", "{text}", "{output}"],
      model: "voice.onnx",
      cache: [dir: dir]
    ]

    assert Local.synthesize("Say this", opts) == {:ok, %{audio: "pcm-wav", mime: "audio/wav"}}
    assert File.read!(seen) == "voice.onnx|Say this"

    for path <- String.split(File.read!(seen <> ".paths")),
        do: refute(File.exists?(path))

    assert Local.synthesize("x", Keyword.put(opts, :format, "flac")) ==
             {:ok, %{audio: "pcm-wav", mime: "audio/flac"}}

    assert Local.synthesize("x", Keyword.put(opts, :model, "none.onnx")) == {:error, :not_found}

    assert Local.synthesize("x", Keyword.put(opts, :format, "aiff")) ==
             {:error, {:unsupported_format, "aiff"}}
  end

  @tag :tmp_dir
  test "local gives a failure and a timeout as errors, and checks availability",
       %{tmp_dir: dir} do
    verified_model(dir, "m.gguf")
    opts = [model: "m.gguf", cache: [dir: dir]]

    assert Local.synthesize("x", [command: ["sh", "-c", "echo no model >&2; exit 3"]] ++ opts) ==
             {:error, {:exit_status, 3, "no model\n"}}

    assert Local.synthesize("x", [command: ["sleep", "5"], timeout_ms: 200] ++ opts) ==
             {:error, :timeout}

    assert Local.available?([command: ["sh"]] ++ opts)
    refute Local.available?([command: [Path.join(dir, "missing")]] ++ opts)
    refute Local.available?(command: ["sh"], model: "none.gguf", cache: [dir: dir])
    refute Local.available?([])
  end
end
