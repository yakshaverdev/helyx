defmodule Helyx.VoiceTest do
  use ExUnit.Case, async: true

  alias Helyx.Voice
  alias Helyx.Voice.{Cleanup, ModelCache}
  alias Helyx.Voice.Transcriber.{Cloud, Local}

  # A transcriber that gives a fixed transcript and reports its call.
  defmodule Echo do
    @moduledoc false
    @behaviour Helyx.Voice.Transcriber

    @impl true
    def transcribe(audio, opts) do
      send(opts[:test], {:transcribe, audio})
      {:ok, opts[:text] || "raw text"}
    end
  end

  setup do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Helyx.Provider.Fake]})
    %{core: core}
  end

  @tag :tmp_dir
  test "a verified model is found; a changed, missing, or unverified one is not", %{tmp_dir: dir} do
    path = Path.join(dir, "model.gguf")
    File.write!(path, "weights")
    sha = Base.encode16(:crypto.hash(:sha256, "weights"), case: :lower)

    assert ModelCache.find("model.gguf", dir: dir) == {:error, :unverified}
    assert ModelCache.find("other.gguf", dir: dir) == {:error, :not_found}

    assert ModelCache.find("../model.gguf", dir: dir) ==
             {:error, {:invalid_name, "../model.gguf"}}

    assert {:error, {:checksum_mismatch, ^sha}} =
             ModelCache.verify(path, String.duplicate("0", 64))

    assert ModelCache.verify(path, String.upcase(sha)) == :ok
    assert ModelCache.find("model.gguf", dir: dir) == {:ok, path}
    assert ModelCache.find("model.gguf", dir: dir, sha256: sha) == {:ok, path}

    assert ModelCache.find("model.gguf", dir: dir, sha256: String.duplicate("0", 64)) ==
             {:error, :unverified}

    File.write!(path, "other weights")
    assert ModelCache.find("model.gguf", dir: dir) == {:error, :unverified}
  end

  @tag :tmp_dir
  test "a fallback directory serves a model with a millisecond sidecar", %{tmp_dir: dir} do
    [main, fallback] = for name <- ["main", "fallback"], do: Path.join(dir, name)
    File.mkdir_p!(main)
    File.mkdir_p!(fallback)
    path = Path.join(fallback, "m.onnx")
    File.write!(path, "w")
    stat = File.stat!(path, time: :posix)
    stamp = [stat.size, stat.mtime * 1000 + 789, stat.inode, stat.major_device]
    File.write!(path <> ".verified", Enum.join(["abc" | stamp], ":"))

    assert ModelCache.find("m.onnx", dir: main) == {:error, :not_found}
    assert ModelCache.find("m.onnx", dir: main, fallback_dirs: [fallback]) == {:ok, path}
  end

  test "the entry checks the audio size and passes the options on" do
    assert Voice.transcribe("", transcriber: Echo, test: self()) == {:error, :empty_audio}

    big = :binary.copy("a", Voice.max_audio_bytes() + 1)
    assert Voice.transcribe(big, transcriber: Echo, test: self()) == {:error, :audio_too_large}
    refute_received {:transcribe, _}

    assert Voice.transcribe("pcm", transcriber: Echo, test: self()) == {:ok, "raw text"}
    assert_received {:transcribe, "pcm"}
  end

  test "the entry cleans the transcript, and keeps it raw when cleanup fails", %{core: core} do
    :ok = Helyx.Provider.Fake.script(core, "clean", [["  Clean text. "]])
    opts = [transcriber: Echo, test: self(), core: core]

    assert Voice.transcribe("pcm", [cleanup_model: "fake/clean"] ++ opts) == {:ok, "Clean text."}

    assert Voice.transcribe("pcm", [cleanup_model: "fake/unscripted"] ++ opts) ==
             {:ok, "raw text"}
  end

  test "cleanup sends the transcript, draft, terms, and cue, and bounds them", %{core: core} do
    dictionary = [project: ["Helyx", "GenServer"], personal: ["GenServer", "Akka"]]

    {:ok, prompt} =
      Cleanup.clean(core, "fake/echo", "use gen server",
        draft: "Earlier text",
        dictionary: dictionary
      )

    assert prompt =~ "<transcript>\nuse gen server\n</transcript>"
    assert prompt =~ "<draft>\nEarlier text\n</draft>"
    assert prompt =~ "<dictionary>\nHelyx\nGenServer\nAkka\n</dictionary>"
    assert {:ok, system} = Cleanup.clean(core, "fake/system", "x", correction_cue: "undo that")
    assert system =~ ~s("undo that")
    assert {:ok, system} = Cleanup.clean(core, "fake/system", "x", [])
    assert system =~ ~s("scratch that")

    many = for i <- 1..150, do: "term#{i}"
    terms = Cleanup.terms(project: ["p"], personal: many)
    assert length(terms) == 100 and hd(terms) == "p"

    big = :binary.copy("a", 64 * 1024 + 1)
    assert Cleanup.clean(core, "fake/echo", big, []) == {:error, :transcript_too_large}
  end

  test "cloud posts a multipart form and gives the text" do
    test = self()

    plug = fn conn ->
      conn = Plug.Parsers.call(conn, Plug.Parsers.init(parsers: [:multipart], pass: ["*/*"]))
      upload = conn.body_params["file"]
      auth = Plug.Conn.get_req_header(conn, "authorization")
      send(test, {:request, conn.request_path, auth, Map.delete(conn.body_params, "file")})
      send(test, {:file, upload.filename, File.read!(upload.path)})
      Req.Test.json(conn, %{"text" => "hello world"})
    end

    opts = [
      base_url: "http://stt.test/v1",
      api_key: "sk-test",
      language: "de",
      prompt: "Helyx, GenServer",
      filename: "clip.webm",
      req_options: [plug: plug]
    ]

    assert Cloud.transcribe("audio-bytes", opts) == {:ok, "hello world"}
    assert_received {:request, "/v1/audio/transcriptions", ["Bearer sk-test"], params}

    assert params == %{
             "model" => "gpt-4o-mini-transcribe",
             "language" => "de",
             "prompt" => "Helyx, GenServer",
             "response_format" => "json"
           }

    assert_received {:file, "clip.webm", "audio-bytes"}
  end

  test "cloud gives an error status with its message" do
    plug = fn conn ->
      conn
      |> Plug.Conn.put_status(401)
      |> Req.Test.json(%{"error" => %{"message" => "bad key"}})
    end

    assert Cloud.transcribe("a",
             api_key: "k",
             base_url: "http://stt.test",
             req_options: [plug: plug]
           ) ==
             {:error, {:http_status, 401, "bad key"}}
  end

  @tag :tmp_dir
  test "local runs the command on the model and a temporary audio file", %{tmp_dir: dir} do
    model = Path.join(dir, "asr.gguf")
    File.write!(model, "w")
    :ok = ModelCache.verify(model, Base.encode16(:crypto.hash(:sha256, "w"), case: :lower))
    seen = Path.join(dir, "audio-path")

    # `$3` records the audio path; the language flag and code come last, as `$4` and `$5`.
    script =
      ~S{printf ' %s|%s|%s %s \n' "$(basename "$1")" "$(cat "$2")" "$4" "$5"; echo "$2" > "$3"}

    opts = [
      command: ["sh", "-c", script, "sh", "{model}", "{audio}", seen],
      model: "asr.gguf",
      cache: [dir: dir]
    ]

    assert Local.transcribe("pcm", [language: "fr"] ++ opts) == {:ok, "asr.gguf|pcm|-l fr"}
    refute File.exists?(String.trim(File.read!(seen)))

    assert Local.transcribe("pcm", [language: "fr", language_flag: "--lang"] ++ opts) ==
             {:ok, "asr.gguf|pcm|--lang fr"}

    assert Local.transcribe("pcm", Keyword.put(opts, :model, "none.gguf")) == {:error, :not_found}
  end

  @tag :tmp_dir
  test "local gives a failed exit and a timeout as errors", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "m.gguf"), "w")

    :ok =
      ModelCache.verify(
        Path.join(dir, "m.gguf"),
        Base.encode16(:crypto.hash(:sha256, "w"), case: :lower)
      )

    opts = [model: "m.gguf", cache: [dir: dir]]

    assert Local.transcribe("pcm", [command: ["sh", "-c", "echo no model >&2; exit 3"]] ++ opts) ==
             {:error, {:exit_status, 3, "no model\n"}}

    assert Local.transcribe("pcm", [command: ["sleep", "5"], timeout_ms: 200] ++ opts) ==
             {:error, :timeout}
  end
end
