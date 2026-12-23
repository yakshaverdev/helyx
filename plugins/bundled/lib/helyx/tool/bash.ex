defmodule Helyx.Tool.Bash do
  @keep_bytes 4 * Helyx.Text.max_bytes()

  @default_timeout_s 120
  @max_timeout_s 600
  @default_background_s 3_600
  @max_background_s 86_400

  @max_output_bytes 64 * 1_048_576
  @max_command_bytes 200

  @workdir_error "workdir must be a string with no NUL byte"

  @secret_env_names MapSet.new([
                      "OPENAI_API_KEY",
                      "ANTHROPIC_API_KEY",
                      "ANTHROPIC_AUTH_TOKEN",
                      "CLAUDE_CODE_OAUTH_TOKEN",
                      "AWS_ACCESS_KEY_ID",
                      "AWS_SECRET_ACCESS_KEY",
                      "AWS_SESSION_TOKEN",
                      "GEMINI_API_KEY",
                      "GOOGLE_API_KEY",
                      "OPENROUTER_API_KEY",
                      "XAI_API_KEY",
                      "GROQ_API_KEY",
                      "MISTRAL_API_KEY",
                      "DEEPSEEK_API_KEY",
                      "PERPLEXITY_API_KEY",
                      "COHERE_API_KEY",
                      "TOGETHER_API_KEY",
                      "FIREWORKS_API_KEY",
                      "HELYX_SERVER_TOKEN",
                      "HELYX_MCP_TOKEN"
                    ])

  @sandbox_env_names MapSet.new([
                       "DBUS_SESSION_BUS_ADDRESS",
                       "DBUS_SYSTEM_BUS_ADDRESS",
                       "SSH_AUTH_SOCK"
                     ])

  @secret_env_pattern ~r/\AHELYX_(?:.*_)?(?:TOKEN|SECRET|KEY)\z|_(?:API_KEY|SECRET_KEY)\z/

  @moduledoc """
  Runs a shell command in the working directory with `bash -c`. The arguments
  are `command`, `timeout`, `workdir`, and `background`.

  `timeout` is in seconds from 1 to #{@max_timeout_s}, #{@default_timeout_s} by
  default; at the limit the tool releases the command group as an abort does
  (TERM, a grace, KILL), and the result is an error with the output so far
  (`docs/features/bash-timeout.md`).

  `workdir` is expanded against the session folder with `Path.expand/2`
  (`docs/features/bash-workdir.md`). `background: true` returns at once with
  the process group and the output file, and the end of the run arrives as a
  message (`docs/features/background-bash.md`).

  stdout and stderr are merged, only the last #{@keep_bytes} bytes are kept,
  a non-zero exit code goes in the text, and the result is an error only when
  the command could not start or timed out. stdin is `/dev/null`, and the
  call returns when stdout closes, so a background child that keeps stdout
  open holds the call until it exits.

  Commands are wrapped with `Helyx.Sandbox` (macOS `sandbox-exec` or Linux
  `bwrap` when available, configurable via `:bash_sandbox`) to restrict
  filesystem writes and mask sensitive home credential paths, alongside
  unsetting known provider and server secret environment variables in the
  child environment. Inside the sandbox, `.git/hooks` and `.git/config` are
  read-only.
  """

  @behaviour Helyx.Tool

  alias Helyx.Tool.Args

  defmodule Out do
    @moduledoc false
    defstruct tail: "", dropped?: false, file: nil, written: 0, error: nil
  end

  @impl true
  def name, do: "bash"

  @impl true
  def description do
    "Run a shell command in the working directory. Returns stdout and stderr, " <>
      "the last #{Helyx.Text.max_lines()} lines or #{div(Helyx.Text.max_bytes(), 1024)} KB, " <>
      "and the exit code when it is not zero. The command group is released after `timeout` " <>
      "seconds, #{@default_timeout_s} by default, at most #{@max_timeout_s}. " <>
      "`workdir` runs the command in another folder: relative to the working directory, " <>
      "absolute, or under `~/`, the home folder. " <>
      "`background: true` returns at once with the process group and an output file; " <>
      "the command runs on, and its end arrives later as a message, so do not poll. " <>
      "A background `timeout` is #{@default_background_s} seconds by default, " <>
      "at most #{@max_background_s}. Stop it with `kill -TERM -- -<group>`. " <>
      "In the sandbox, `.git/hooks` and `.git/config` are read-only."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "command" => %{"type" => "string"},
        "timeout" => %{"type" => "integer", "minimum" => 1, "maximum" => @max_background_s},
        "workdir" => %{"type" => "string"},
        "background" => %{"type" => "boolean", "default" => false}
      },
      "required" => ["command"]
    }
  end

  @impl true
  def check, do: check(&System.find_executable/1)

  @doc false
  def check(find) do
    if find.("perl") do
      :ok
    else
      {:error, "perl not found: the bash tool needs perl to watch its commands"}
    end
  end

  # Reject NUL bytes explicitly because port argv entries are NUL-terminated C strings.
  @impl true
  def run(_args, nil), do: {:error, "no working directory is set for this session"}

  def run(args, cwd) do
    with {:ok, args} <- Args.check(args, parameters()),
         :ok <- no_nul(args["command"]),
         {:ok, timeout_s} <- timeout(args["timeout"], args["background"]),
         {:ok, dir} <- workdir(args["workdir"], cwd) do
      if args["background"],
        do: run_background(args["command"], dir, cwd, timeout_s * 1000),
        else: run_command(args["command"], dir, cwd, timeout_s * 1000)
    end
  end

  defp no_nul(command) do
    if String.contains?(command, <<0>>),
      do: {:error, "the command contains a NUL byte"},
      else: :ok
  end

  defp timeout(nil, true), do: {:ok, @default_background_s}
  defp timeout(nil, false), do: {:ok, @default_timeout_s}

  defp timeout(s, false) when s > @max_timeout_s,
    do: {:error, "timeout must be an integer from 1 to #{@max_timeout_s} (seconds)"}

  defp timeout(s, _background), do: {:ok, s}

  defp workdir(_path, cwd) when not is_binary(cwd) or cwd == "",
    do: {:error, "the command did not start: session working directory is empty"}

  defp workdir(nil, cwd), do: {:ok, cwd}

  defp workdir(path, cwd) do
    if String.contains?(path, <<0>>),
      do: {:error, @workdir_error},
      else: {:ok, Path.expand(path, cwd)}
  end

  @impl true
  defdelegate release(handles, mode, deadline), to: Helyx.Watchdog.Group

  defp run_command(command, dir, session_cwd, limit_ms) do
    deadline = System.monotonic_time(:millisecond) + limit_ms

    with {:started, port, pre, handles} <- start(command, dir, session_cwd),
         do: result(port, add(%Out{}, pre), handles, deadline, limit_ms)
  end

  defp run_background(command, dir, session_cwd, limit_ms) do
    deadline = System.monotonic_time(:millisecond) + limit_ms

    with {:ok, %{id: id, dir: bg_dir}} <- Helyx.Tool.background(),
         path = Path.join(bg_dir, id <> ".out"),
         {:ok, file} <- open(path),
         {:started, port, pre, handles} <- start(command, dir, session_cwd) do
      {:command, group, _record} = List.keyfind(handles, :command, 0)

      :ok =
        Helyx.Tool.started(
          "Process group: #{group}\nOutput file: #{path}\n" <>
            "Stop it with `kill -TERM -- -#{group}`. Its end arrives as a message."
        )

      {status, text} = result(port, add(%Out{file: file}, pre), handles, deadline, limit_ms)
      {status, "Command: " <> first_line(command) <> "\n" <> text}
    end
  end

  # `:exclusive` ensures a new file so symlinks at `path` are never followed.
  defp open(path) do
    case File.open(path, [:write, :exclusive, :raw, :binary]) do
      {:ok, file} ->
        {:ok, file}

      {:error, reason} ->
        {:error, "the output file could not be made: #{:file.format_error(reason)}"}
    end
  end

  defp first_line(command) do
    [line | _] = String.split(command, "\n", parts: 2)
    Helyx.Text.cap(line, @max_command_bytes, :head)
  end

  defp start(command, dir, session_cwd) do
    bash = System.find_executable("bash") || "/bin/bash"
    raw_argv = [bash, "-c", command]

    with {:ok, argv} <- Helyx.Sandbox.wrap(raw_argv, dir, sandbox_opts(session_cwd)),
         sandboxed? = argv != raw_argv,
         {:started, _port, _pre, _handles} = started <-
           Helyx.Watchdog.start(argv, dir, nil, unset: unset_env_names(sandboxed?)) do
      started
    else
      {:error, reason} -> {:error, "the command did not start: " <> reason}
    end
  end

  defp sandbox_opts(session_cwd) do
    base =
      if is_binary(session_cwd) and session_cwd != "",
        do: [default_root: session_cwd],
        else: []

    case Helyx.Tool.background_dir() do
      dir when is_binary(dir) and dir != "" ->
        expanded = Path.expand(dir)

        if String.starts_with?(expanded, "/tmp/") and File.dir?(expanded) do
          Keyword.put(base, :extra_read, [expanded])
        else
          base
        end

      _other ->
        base
    end
  end

  @doc false
  def secret_env?(name) when is_binary(name) do
    MapSet.member?(@secret_env_names, name) or Regex.match?(@secret_env_pattern, name)
  end

  defp unset_env_names(sandboxed?) do
    for {name, _value} <- System.get_env(),
        secret_env?(name) or (sandboxed? and MapSet.member?(@sandbox_env_names, name)),
        do: name
  end

  defp result(port, out, handles, deadline, limit_ms) do
    case collect(port, out, deadline) do
      {:timeout, out} ->
        out = stop(port, handles, out)

        {:error,
         render(out) <>
           "\nTimed out after #{div(limit_ms, 1000)} s: the command group was released."}

      {:exit, out, 0} ->
        {:ok, render(out)}

      {:exit, out, status} ->
        {:ok, render(out) <> "\nExit code: #{status}"}
    end
  end

  # Drain output concurrently with group release so TERM-trap output is bounded instead of piling up in the mailbox.
  defp stop(port, handles, out) do
    deadline = System.monotonic_time(:millisecond) + Helyx.Watchdog.Group.max_cancel_ms()
    release = Task.async(fn -> release(handles, :cancel, deadline) end)

    out =
      case collect(port, out, deadline) do
        {:timeout, out} ->
          Helyx.Watchdog.close(port)
          out

        {:exit, out, _status} ->
          out
      end

    left = max(deadline - System.monotonic_time(:millisecond), 0)
    _held = Task.yield(release, left) || Task.shutdown(release, :brutal_kill)
    out
  end

  @doc false
  def render(%Out{} = out) do
    text =
      case out.tail do
        "" -> "(no output)"
        tail -> Helyx.Text.truncate(tail, :tail)
      end

    notes = [
      out.dropped? && "[output cut: only the last #{@keep_bytes} bytes were kept]\n",
      out.written > @max_output_bytes &&
        "[the command wrote #{out.written} bytes; the output file holds the first #{@max_output_bytes}]\n",
      out.error && "[the output file could not be written: #{out.error}]\n"
    ]

    IO.iodata_to_binary([for(note <- notes, note, do: note), text])
  end

  # Check the deadline before receiving so queued port output cannot starve the timeout.
  defp collect(port, out, deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      left when left <= 0 ->
        {:timeout, out}

      left ->
        receive do
          {^port, {:data, data}} -> collect(port, add(out, data), deadline)
          {^port, {:exit_status, status}} -> {:exit, out, status}
        after
          left -> {:timeout, out}
        end
    end
  end

  @doc false
  def add(%Out{} = out, data) do
    {tail, cut?} = keep_tail(out.tail <> data)
    write(%{out | tail: tail, dropped?: out.dropped? or cut?}, data)
  end

  defp write(%Out{file: nil} = out, _data), do: out

  defp write(%Out{written: written} = out, data) when written >= @max_output_bytes,
    do: %{out | written: written + byte_size(data)}

  defp write(%Out{file: file, written: written} = out, data) do
    part = binary_part(data, 0, min(@max_output_bytes - written, byte_size(data)))

    case :file.write(file, part) do
      :ok -> %{out | written: written + byte_size(data)}
      {:error, reason} -> %{out | file: nil, error: to_string(:file.format_error(reason))}
    end
  end

  # Trim at 2x the cap to amortize copies; any split UTF-8 char at the start is repaired on output.
  @doc false
  def keep_tail(acc) when byte_size(acc) <= 2 * @keep_bytes, do: {acc, false}
  def keep_tail(acc), do: {binary_part(acc, byte_size(acc) - @keep_bytes, @keep_bytes), true}
end
