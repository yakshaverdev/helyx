defmodule Helyx.Voice.Synthesizer.System do
  @moduledoc """
  Synthesizes speech with the text-to-speech command of the OS: macOS
  `say` (AIFF audio) or Linux `espeak-ng` / `espeak` (WAV audio). It needs
  no model and no network.

  The text goes to a temporary file, and the command writes the audio to
  another temporary file; both are removed at the end. The command runs
  under `Helyx.Watchdog` in its own process group, so a timeout leaves no
  process behind.

  Options:

    * `:program` - the command, a name on `PATH` or a path; its base name
      `say` selects the `say` flags, any other the `espeak` flags (default
      the first of `say`, `espeak-ng`, `espeak` on `PATH`).
    * `:voice` - the voice name (`say -v`, `espeak -v`).
    * `:rate` - the rate in words per minute (`say -r`, `espeak -s`).
    * `:timeout_ms` - the time limit of the command (default 60 000).

  `available?/0` is true when one of `say`, `espeak-ng`, or `espeak` is on
  `PATH`.
  """

  @behaviour Helyx.Voice.Synthesizer

  alias Helyx.Voice.Command

  @programs ~w(say espeak-ng espeak)
  @default_timeout_ms 60_000

  @impl true
  def synthesize(text, opts) do
    case program(opts[:program]) do
      nil -> {:error, {:not_found, opts[:program] || @programs}}
      path -> run(path, Path.basename(path) == "say", text, opts)
    end
  end

  @impl true
  def available?, do: Enum.any?(@programs, &System.find_executable/1)

  defp program(nil), do: Enum.find_value(@programs, &System.find_executable/1)
  defp program(name), do: System.find_executable(name)

  defp run(path, say?, text, opts) do
    {ext, mime} = if say?, do: {"aiff", "audio/aiff"}, else: {"wav", "audio/wav"}

    Command.with_temp(["txt", ext], fn [input, output] ->
      File.write!(input, text)
      argv = [path, "-f", input | flags(say?, output, opts)]

      with {:ok, _out} <- Command.run(argv, Keyword.get(opts, :timeout_ms, @default_timeout_ms)) do
        Command.read_audio(output, mime)
      end
    end)
  end

  defp flags(say?, output, opts) do
    {out_flag, rate_flag} = if say?, do: {"-o", "-r"}, else: {"-w", "-s"}

    [out_flag, output] ++
      flag("-v", opts[:voice]) ++ flag(rate_flag, opts[:rate])
  end

  defp flag(_flag, nil), do: []
  defp flag(flag, value), do: [flag, to_string(value)]
end
