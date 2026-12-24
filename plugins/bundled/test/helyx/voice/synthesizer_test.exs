defmodule Helyx.Voice.SynthesizerTest do
  use ExUnit.Case, async: true

  alias Helyx.Voice.ModelCache
  alias Helyx.Voice.Synthesizer.{Cloud, Local, System}

  defp audio(bytes, mime), do: {:ok, %{audio: bytes, mime: mime}}

  defp script(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
    path
  end

  test "Cloud posts JSON, maps formats to MIME, and handles HTTP and transport errors" do
    test = self()

    ok_plug = fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      auth = Plug.Conn.get_req_header(conn, "authorization")
      send(test, {:req, conn.request_path, auth, Jason.decode!(body)})

      conn
      |> Plug.Conn.put_resp_content_type("application/octet-stream")
      |> Plug.Conn.send_resp(200, "bytes")
    end

    base = [base_url: "http://tts.test/v1", api_key: "sk-test", req_options: [plug: ok_plug]]
    res = Cloud.synthesize("Hello there", [voice: "nova", speed: 1.5] ++ base)
    assert res == audio("bytes", "audio/mpeg")
    assert_received {:req, "/v1/audio/speech", ["Bearer sk-test"], body}

    assert body == %{
             "model" => "gpt-4o-mini-tts",
             "input" => "Hello there",
             "voice" => "nova",
             "response_format" => "mp3",
             "speed" => 1.5
           }

    for {format, expected} <- [
          {"mp3", audio("bytes", "audio/mpeg")},
          {"wav", audio("bytes", "audio/wav")},
          {"opus", audio("bytes", "audio/ogg")},
          {"aac", audio("bytes", "audio/aac")},
          {"flac", audio("bytes", "audio/flac")},
          {"pcm", {:error, {:unsupported_format, "pcm"}}}
        ] do
      assert Cloud.synthesize("hi", [format: format] ++ base) == expected, format
    end

    err_plug = fn conn ->
      conn |> Plug.Conn.put_status(401) |> Req.Test.json(%{"error" => %{"message" => "bad key"}})
    end

    put = &Keyword.put(base, :req_options, plug: &1)
    assert Cloud.synthesize("hi", put.(err_plug)) == {:error, {:http_status, 401, "bad key"}}
    timeout = &Req.Test.transport_error(&1, :timeout)
    assert {:error, %Req.TransportError{reason: :timeout}} = Cloud.synthesize("hi", put.(timeout))
    assert Cloud.available?(api_key: "sk-test")
    refute Cloud.available?(api_key: "")
    refute Cloud.available?(api_key: nil)
  end

  @tag :tmp_dir
  test "System runs say and espeak-ng, cleans temp files, and maps errors", %{tmp_dir: dir} do
    seen = Path.join(dir, "seen")

    say =
      script(dir, "say", """
      printf '%s|%s|%s|%s' "$(cat "$2")" "$3" "$6" "$8" > "#{seen}"
      printf 'aiff-bytes' > "$4"
      echo log line
      """)

    say_res = System.synthesize("Hi Mac", program: say, voice: "Samantha", rate: 180)
    assert say_res == audio("aiff-bytes", "audio/aiff")
    assert File.read!(seen) == "Hi Mac|-o|Samantha|180"

    espeak =
      script(dir, "espeak-ng", """
      printf '%s|%s|%s|%s' "$(cat "$2")" "$3" "$5" "$6" > "#{seen}"
      echo "$2" >> "#{seen}.paths"; echo "$4" >> "#{seen}.paths"
      echo warning >&2
      printf 'wav-bytes' > "$4"
      """)

    esp = System.synthesize("Hi Linux", program: espeak, rate: 150)
    assert esp == audio("wav-bytes", "audio/wav")
    assert File.read!(seen) == "Hi Linux|-w|-s|150"
    paths = String.split(File.read!(seen <> ".paths"), "\n", trim: true)
    for path <- paths, do: refute(File.exists?(path))

    missing = Path.join(dir, "missing-espeak")
    fail = script(dir, "espeak", "echo bad voice; exit 2\n")
    slow = script(dir, "say", "sleep 5\n")

    for {label, opts, expected} <- [
          {"missing", [program: missing], {:error, {:not_found, missing}}},
          {"exit status", [program: fail], {:error, {:exit_status, 2, "bad voice\n"}}},
          {"no audio", [program: script(dir, "espeak-s", "exit 0\n")], {:error, :no_audio}},
          {"timeout", [program: slow, timeout_ms: 200], {:error, :timeout}}
        ] do
      assert System.synthesize("hi", opts) == expected, label
    end
  end

  @tag :tmp_dir
  test "Local runs command, maps formats/errors, and checks availability", %{tmp_dir: dir} do
    model = Path.join(dir, "voice.onnx")
    File.write!(model, "w")
    :ok = ModelCache.verify(model, Base.encode16(:crypto.hash(:sha256, "w"), case: :lower))
    seen = Path.join(dir, "seen")

    tts =
      script(dir, "fake-piper", """
      printf '%s|%s' "$(basename "$1")" "$(cat "$2")" > "#{seen}"
      echo "$2 $3" > "#{seen}.paths"
      printf 'pcm-wav' > "$3"
      """)

    base = [model: "voice.onnx", cache: [dir: dir]]
    cmd = [tts, "{model}", "{text}", "{output}"]
    assert Local.synthesize("Say this", [command: cmd] ++ base) == audio("pcm-wav", "audio/wav")
    assert File.read!(seen) == "voice.onnx|Say this"
    for path <- String.split(File.read!(seen <> ".paths")), do: refute(File.exists?(path))

    fail = ["sh", "-c", "echo no model >&2; exit 3"]

    for {label, extra, expected} <- [
          {"flac", [command: cmd, format: "flac"], audio("pcm-wav", "audio/flac")},
          {"missing model", [command: cmd, model: "none.onnx"], {:error, :not_found}},
          {"bad fmt", [command: cmd, format: "aiff"], {:error, {:unsupported_format, "aiff"}}},
          {"exit status", [command: fail], {:error, {:exit_status, 3, "no model\n"}}},
          {"timeout", [command: ["sleep", "5"], timeout_ms: 200], {:error, :timeout}}
        ] do
      assert Local.synthesize("x", Keyword.merge(base, extra)) == expected, label
    end

    for {label, opts, expected} <- [
          {"valid", [command: ["sh"]] ++ base, true},
          {"missing bin", [command: [Path.join(dir, "missing")]] ++ base, false},
          {"missing model", [command: ["sh"], model: "none.onnx", cache: [dir: dir]], false},
          {"empty", [], false}
        ] do
      assert Local.available?(opts) == expected, label
    end
  end
end

defmodule Helyx.Voice.SynthesizerEnvTest do
  # Not async: mutates `OPENAI_API_KEY` and global `:helyx_plugins` app env.
  use ExUnit.Case, async: false

  alias Helyx.Voice.Synthesizer.Cloud

  test "Cloud.available? ignores legacy :voice_synthesizer app env" do
    prev_env = System.get_env("OPENAI_API_KEY")
    prev_app = Application.fetch_env(:helyx_plugins, :voice_synthesizer)

    on_exit(fn ->
      if prev_env,
        do: System.put_env("OPENAI_API_KEY", prev_env),
        else: System.delete_env("OPENAI_API_KEY")

      case prev_app do
        {:ok, val} -> Application.put_env(:helyx_plugins, :voice_synthesizer, val)
        :error -> Application.delete_env(:helyx_plugins, :voice_synthesizer)
      end
    end)

    System.delete_env("OPENAI_API_KEY")
    Application.put_env(:helyx_plugins, :voice_synthesizer, api_key: "sk-legacy")
    refute Cloud.available?()
    refute Cloud.available?([])
    assert Cloud.available?(api_key: "sk-explicit")

    System.put_env("OPENAI_API_KEY", "sk-env")
    assert Cloud.available?()
    refute Cloud.available?(api_key: nil)
  end
end
