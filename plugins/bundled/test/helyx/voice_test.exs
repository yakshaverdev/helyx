defmodule Helyx.VoiceTest do
  use ExUnit.Case, async: true

  alias Helyx.Voice
  alias Helyx.Voice.{Cleanup, ModelCache}
  alias Helyx.Voice.Transcriber.{Cloud, Local}

  defmodule Echo do
    @moduledoc false
    @behaviour Helyx.Voice.Transcriber
    @impl true
    def transcribe(audio, opts) do
      send(opts[:test], {:transcribe, audio})
      {:ok, opts[:text] || "raw text"}
    end
  end

  defp sha(data), do: Base.encode16(:crypto.hash(:sha256, data), case: :lower)

  @tag :tmp_dir
  test "ModelCache verifies checksums, changes, and fallback dirs", %{tmp_dir: dir} do
    path = Path.join(dir, "model.gguf")
    File.write!(path, "weights")
    digest = sha("weights")
    zeros = String.duplicate("0", 64)

    assert ModelCache.find("model.gguf", dir: dir) == {:error, :unverified}
    assert ModelCache.find("other.gguf", dir: dir) == {:error, :not_found}
    assert ModelCache.find("../x", dir: dir) == {:error, {:invalid_name, "../x"}}
    assert ModelCache.verify(path, zeros) == {:error, {:checksum_mismatch, digest}}
    assert ModelCache.verify(path, String.upcase(digest)) == :ok
    assert ModelCache.find("model.gguf", dir: dir) == {:ok, path}
    assert ModelCache.find("model.gguf", dir: dir, sha256: digest) == {:ok, path}
    assert ModelCache.find("model.gguf", dir: dir, sha256: zeros) == {:error, :unverified}

    File.write!(path, "other weights")
    assert ModelCache.find("model.gguf", dir: dir) == {:error, :unverified}

    [main, fb] = for sub <- ["main", "fallback"], do: tap(Path.join(dir, sub), &File.mkdir_p!/1)
    fb_path = Path.join(fb, "m.onnx")
    File.write!(fb_path, "w")
    stat = File.stat!(fb_path, time: :posix)
    stamp = [stat.size, stat.mtime * 1000 + 789, stat.inode, stat.major_device]
    File.write!(fb_path <> ".verified", Enum.join(["abc" | stamp], ":"))
    assert ModelCache.find("m.onnx", dir: main) == {:error, :not_found}
    assert ModelCache.find("m.onnx", dir: main, fallback_dirs: [fb]) == {:ok, fb_path}
  end

  test "Voice.transcribe and Cleanup enforce bounds, format prompts, and fall back" do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Helyx.Provider.Fake]})
    :ok = Helyx.Provider.Fake.script(core, "clean", [["  Clean text. "]])
    opts = [transcriber: Echo, test: self(), core: core]
    big_audio = :binary.copy("a", Voice.max_audio_bytes() + 1)

    assert Voice.transcribe("", opts) == {:error, :empty_audio}
    assert Voice.transcribe(big_audio, opts) == {:error, :audio_too_large}
    refute_received {:transcribe, _}
    assert Voice.transcribe("pcm", opts) == {:ok, "raw text"}
    assert_received {:transcribe, "pcm"}
    assert Voice.transcribe("pcm", [cleanup_model: "fake/clean"] ++ opts) == {:ok, "Clean text."}
    assert Voice.transcribe("pcm", [cleanup_model: "fake/missing"] ++ opts) == {:ok, "raw text"}

    dict = [project: ["Helyx", "GenServer"], personal: ["GenServer", "Akka"]]
    clean_opts = [draft: "Earlier text", dictionary: dict]
    assert {:ok, prompt} = Cleanup.clean(core, "fake/echo", "use gen server", clean_opts)
    assert prompt =~ "<transcript>\nuse gen server\n</transcript>"
    assert prompt =~ "<draft>\nEarlier text\n</draft>"
    assert prompt =~ "<dictionary>\nHelyx\nGenServer\nAkka\n</dictionary>"

    assert {:ok, custom} = Cleanup.clean(core, "fake/system", "x", correction_cue: "undo that")
    assert custom =~ ~s("undo that")
    assert {:ok, default} = Cleanup.clean(core, "fake/system", "x", [])
    assert default =~ ~s("scratch that")

    terms = Cleanup.terms(project: ["p"], personal: for(i <- 1..150, do: "term#{i}"))
    assert length(terms) == 100 and hd(terms) == "p"
    big_text = :binary.copy("a", 64 * 1024 + 1)
    assert Cleanup.clean(core, "fake/echo", big_text, []) == {:error, :transcript_too_large}
  end

  test "Cloud posts a multipart form and maps HTTP errors" do
    test = self()

    ok_plug = fn conn ->
      conn = Plug.Parsers.call(conn, Plug.Parsers.init(parsers: [:multipart], pass: ["*/*"]))
      {file, params} = Map.pop!(conn.body_params, "file")
      auth = Plug.Conn.get_req_header(conn, "authorization")
      send(test, {:req, conn.request_path, auth, params, {file.filename, File.read!(file.path)}})
      Req.Test.json(conn, %{"text" => "hello world"})
    end

    opts = [
      base_url: "http://stt.test/v1",
      api_key: "sk-test",
      language: "de",
      prompt: "Helyx, GenServer",
      filename: "clip.webm",
      req_options: [plug: ok_plug]
    ]

    assert Cloud.transcribe("audio-bytes", opts) == {:ok, "hello world"}
    assert_received {:req, "/v1/audio/transcriptions", ["Bearer sk-test"], params, file}
    assert file == {"clip.webm", "audio-bytes"}

    assert params == %{
             "model" => "gpt-4o-mini-transcribe",
             "language" => "de",
             "prompt" => "Helyx, GenServer",
             "response_format" => "json"
           }

    err_plug = fn conn ->
      conn |> Plug.Conn.put_status(401) |> Req.Test.json(%{"error" => %{"message" => "bad key"}})
    end

    err_opts = Keyword.put(opts, :req_options, plug: err_plug)
    assert Cloud.transcribe("a", err_opts) == {:error, {:http_status, 401, "bad key"}}
  end

  @tag :tmp_dir
  test "Local runs command, cleans temp file, and handles errors", %{tmp_dir: dir} do
    model = Path.join(dir, "asr.gguf")
    File.write!(model, "w")
    :ok = ModelCache.verify(model, sha("w"))
    seen = Path.join(dir, "audio-path")

    script =
      ~S{printf ' %s|%s|%s %s \n' "$(basename "$1")" "$(cat "$2")" "$4" "$5"; echo "$2" >> "$3"}

    base = [model: "asr.gguf", cache: [dir: dir]]
    cmd = ["sh", "-c", script, "sh", "{model}", "{audio}", seen]
    lang = [command: cmd, language: "fr", language_flag: "--lang"]
    fail = ["sh", "-c", "echo no model >&2; exit 3"]

    for {label, extra, expected} <- [
          {"default flag", [command: cmd, language: "fr"], {:ok, "asr.gguf|pcm|-l fr"}},
          {"custom flag", lang, {:ok, "asr.gguf|pcm|--lang fr"}},
          {"missing model", [command: cmd, model: "none.gguf"], {:error, :not_found}},
          {"exit status", [command: fail], {:error, {:exit_status, 3, "no model\n"}}},
          {"timeout", [command: ["sleep", "5"], timeout_ms: 200], {:error, :timeout}}
        ] do
      assert Local.transcribe("pcm", Keyword.merge(base, extra)) == expected, label
    end

    paths = seen |> File.read!() |> String.split("\n", trim: true)
    assert length(paths) == 2
    for path <- paths, do: refute(File.exists?(path))
  end
end
