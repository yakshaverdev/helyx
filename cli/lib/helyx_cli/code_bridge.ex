defmodule HelyxCLI.CodeBridge do
  @moduledoc """
  Migration bridge between standalone `helyx_cli` (owner of `helyx`) and Helyx
  Code's dedicated launcher `helyx-code-cli`.

  Preserves existing Code invocations (`helyx code`, `helyx --app code`,
  `serve`, `pair`, `-p`, `--list`, `--new`, directory arguments, and bare
  `helyx` when Code is installed) while preserving stdin/EOF, TTY descriptors,
  exit status, and POSIX signals (SIGTERM, SIGHUP, SIGINT/Ctrl-C), and showing
  a clear install hint when only `helyx_cli` is installed.
  """

  @code_bin "helyx-code-cli"
  @code_commands MapSet.new(~w(code serve pair mobile))
  @code_flags MapSet.new(~w(--app -p --print --list --all --new --resume --session --model))

  # Pure POSIX sh supervisor wrapper:
  # - Preserves fd 0 (piped stdin/EOF or TTY) across background launch via fd 3.
  # - Forwards TERM/HUP/INT to the child and waits for its exact exit status.
  # - Watches the parent BEAM PID so Ctrl-C / SIGINT / SIGKILL killing the escript
  #   always stops the child instead of leaving an orphan.
  @wrapper_script ~S"""
  ppid="$1"
  shift
  exec 3<&0
  "$@" <&3 3<&- &
  child=$!
  exec 3<&-
  trapped=0
  trap 'trapped=1; kill -TERM "$child" 2>/dev/null' TERM
  trap 'trapped=1; kill -HUP "$child" 2>/dev/null' HUP
  trap 'trapped=1; kill -INT "$child" 2>/dev/null' INT
  (
    while kill -0 "$ppid" 2>/dev/null; do
      sleep 0.1
    done
    kill -INT "$child" 2>/dev/null
    sleep 0.2
    kill -TERM "$child" 2>/dev/null
  ) </dev/null >/dev/null 2>&1 &
  watcher=$!
  while :; do
    trapped=0
    wait "$child"
    status=$?
    if [ "$trapped" -eq 1 ]; then
      continue
    fi
    break
  done
  kill "$watcher" 2>/dev/null
  exit "$status"
  """

  @doc "Locates the `helyx-code-cli` executable if Helyx Code is installed."
  @spec find_code_cli(keyword()) :: Path.t() | nil
  def find_code_cli(opts \\ []) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)
    find_exe = Keyword.get(opts, :find_executable, &System.find_executable/1)
    file_regular? = Keyword.get(opts, :file_regular?, &File.regular?/1)

    override = get_env.("HELYX_CODE_CLI")

    cond do
      is_binary(override) and override != "" and file_regular?.(override) ->
        override

      is_binary(exe = find_exe.(@code_bin)) ->
        exe

      true ->
        fallback = Path.expand("~/.local/bin/#{@code_bin}")
        if file_regular?.(fallback), do: fallback, else: nil
    end
  end

  @max_launcher_read_bytes 8_192

  @doc """
  Detects a legacy Helyx Code launcher or shim named `helyx` sitting strictly
  earlier on `PATH` than the running `helyx_cli` binary so upgrading users get
  a clear warning without false positives once `helyx_cli` takes precedence.
  """
  @spec legacy_launcher_warning(keyword()) :: String.t() | nil
  def legacy_launcher_warning(opts \\ []) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)
    read_file = Keyword.get(opts, :read_file, &read_file_head/1)
    self_path = Keyword.get(opts, :self_path, current_binary_path(opts, get_env))
    self_id = file_identity(self_path)
    path_env = get_env.("PATH") || ""

    path_env
    |> String.split(":", trim: true)
    |> Enum.reduce_while(nil, fn dir, _acc ->
      candidate = Path.expand(Path.join(dir, "helyx"))

      cond do
        same_binary?(candidate, self_path, self_id) ->
          {:halt, nil}

        warning = check_legacy_candidate(candidate, read_file) ->
          {:halt, warning}

        true ->
          {:cont, nil}
      end
    end)
  end

  defp same_binary?(_candidate, nil, _self_id), do: false

  defp same_binary?(candidate, self_path, self_id) do
    candidate == self_path or
      (not is_nil(self_id) and file_identity(candidate) == self_id)
  end

  defp file_identity(nil), do: nil

  defp file_identity(path) do
    case File.stat(path) do
      {:ok, %File.Stat{major_device: dev, inode: inode}} -> {dev, inode}
      _ -> nil
    end
  end

  defp read_file_head(path) do
    case File.open(path, [:read, :binary]) do
      {:ok, io} ->
        try do
          case IO.binread(io, @max_launcher_read_bytes) do
            data when is_binary(data) -> {:ok, data}
            :eof -> {:ok, ""}
            {:error, reason} -> {:error, reason}
          end
        after
          File.close(io)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp check_legacy_candidate(candidate, read_file) do
    with {:ok, content} <- read_file.(candidate),
         true <- legacy_code_launcher?(content) do
      "Warning: legacy Helyx Code launcher found earlier on PATH at #{candidate}. " <>
        "Remove #{candidate} or re-run `mix helyx.install` (in apps/coding_agent) so `helyx` resolves directly to helyx_cli."
    else
      _ -> nil
    end
  end

  defp legacy_code_launcher?(content) do
    String.contains?(content, "CodingAgent.CLI.main") or
      String.contains?(content, @code_bin)
  end

  defp current_binary_path(opts, get_env) do
    burrito_opts =
      [get_env: get_env] ++ Keyword.take(opts, [:mix_loaded?, :code_root])

    if HelyxCLI.Application.standalone_burrito?(burrito_opts) do
      case get_env.("__BURRITO_BIN_PATH") do
        path when is_binary(path) and path != "" -> Path.expand(path)
        _ -> current_escript_path()
      end
    else
      current_escript_path()
    end
  end

  defp current_escript_path do
    case :escript.script_name() do
      name when is_list(name) and name != [] -> Path.expand(List.to_string(name))
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc "Returns true when `argv` is a Helyx Code command or legacy invocation."
  @spec code_invocation?([String.t()], keyword()) :: boolean()
  def code_invocation?(argv, opts \\ [])

  def code_invocation?([], _opts), do: false

  def code_invocation?([first | _rest], opts) do
    dir? = Keyword.get(opts, :dir?, &File.dir?/1)

    MapSet.member?(@code_commands, first) or
      MapSet.member?(@code_flags, first) or
      Enum.any?(@code_flags, &String.starts_with?(first, &1 <> "=")) or
      dir?.(first)
  end

  @doc """
  Delegates `argv` to `helyx-code-cli`, inheriting stdin/stdout/stderr/TTY directly
  via `:nouse_stdio`, swapping `:erl_signal_handler` so SIGTERM/SIGHUP wait for the
  child's real exit status, and tying child lifetime to the escript PID so SIGINT /
  Ctrl-C never leaves an orphan process.
  """
  @spec delegate(Path.t(), [String.t()], keyword()) :: non_neg_integer()
  def delegate(executable, argv, opts \\ []) do
    runner = Keyword.get(opts, :run_cmd, &default_run_cmd/2)
    runner.(executable, argv)
  end

  @doc """
  Helpful message shown when a user runs a Helyx Code command without Code
  installed. Omits raw argument values so secrets/pairing links never leak.
  """
  @spec install_hint([String.t()]) :: String.t()
  def install_hint(argv) do
    label = command_label(argv)

    """
    #{label} requires Helyx Code (`#{@code_bin}`), which is not installed.

    Install Helyx Code from the repository:
      cd apps/coding_agent && mix helyx.install

    Or run `helyx new <app>` to create a standalone Helyx product.
    """
    |> String.trim_trailing()
  end

  defp command_label([first | _]) when first in ~w(code serve pair mobile),
    do: "`helyx #{first}`"

  defp command_label(["--app", "code" | _]), do: "`helyx --app code`"
  defp command_label(_), do: "That command"

  @burrito_env_vars ~w(__BURRITO __BURRITO_BIN_PATH _IS_TTY RELEASE_ROOT RELEASE_SYS_CONFIG ROOTDIR BINDIR)

  defp default_run_cmd(executable, argv) do
    sh = System.find_executable("sh") || "/bin/sh"
    args = ["-c", @wrapper_script, "helyx-bridge", System.pid(), executable | argv]
    port_opts = [:nouse_stdio, :exit_status, args: args] ++ burrito_clean_env_opts()
    port = Port.open({:spawn_executable, sh}, port_opts)
    os_pid = port_os_pid(port)
    forwarder = install_signal_forwarder(os_pid)

    try do
      receive do
        {^port, {:exit_status, status}} -> status
      end
    after
      remove_signal_forwarder(forwarder)
    end
  end

  # When running inside a Burrito standalone binary, scrub Burrito's ERTS/release
  # env vars and remove `<RELEASE_ROOT>/{bin,erts-*/bin}` from PATH so a delegated
  # `helyx-code-cli` BEAM process (or shell commands it runs, like `helyx reload`)
  # never inherits our embedded ROOTDIR/BINDIR or resolves to the release script.
  @doc false
  @spec scrub_burrito_path(String.t() | nil, String.t() | nil) :: String.t() | nil
  def scrub_burrito_path(nil, _release_root), do: nil
  def scrub_burrito_path(path_env, nil), do: path_env
  def scrub_burrito_path(path_env, ""), do: path_env

  def scrub_burrito_path(path_env, release_root) do
    root = Path.expand(release_root)
    prefix = root <> "/"

    path_env
    |> String.split(":", trim: true)
    |> Enum.reject(fn dir ->
      expanded = Path.expand(dir)
      expanded == root or String.starts_with?(expanded, prefix)
    end)
    |> Enum.join(":")
  end

  @doc false
  @spec clean_path(keyword()) :: String.t() | nil
  def clean_path(opts \\ []) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)
    path_env = get_env.("PATH")

    if HelyxCLI.Application.standalone_burrito?(opts) do
      scrub_burrito_path(path_env, get_env.("RELEASE_ROOT"))
    else
      path_env
    end
  end

  @doc false
  @spec clean_env_opts([{String.t(), String.t() | false}], keyword()) :: keyword()
  def clean_env_opts(extra_env \\ [], opts \\ []) do
    entries =
      clean_env_pairs(extra_env, opts)
      |> Enum.map(fn
        {k, nil} -> {String.to_charlist(k), false}
        {k, false} -> {String.to_charlist(k), false}
        {k, v} -> {String.to_charlist(k), String.to_charlist(v)}
      end)

    case entries do
      [] -> []
      list -> [env: list]
    end
  end

  @doc false
  @spec clean_cmd_env_opts([{String.t(), String.t() | nil}], keyword()) :: keyword()
  def clean_cmd_env_opts(extra_env \\ [], opts \\ []) do
    entries =
      clean_env_pairs(extra_env, opts)
      |> Enum.map(fn
        {k, false} -> {k, nil}
        {k, v} -> {k, v}
      end)

    case entries do
      [] -> []
      list -> [env: list]
    end
  end

  defp clean_env_pairs(extra_env, opts) do
    base =
      if HelyxCLI.Application.standalone_burrito?(opts) do
        get_env = Keyword.get(opts, :get_env, &System.get_env/1)
        unset = Enum.map(@burrito_env_vars, &{&1, nil})

        path_entry =
          case scrub_burrito_path(get_env.("PATH"), get_env.("RELEASE_ROOT")) do
            cleaned when is_binary(cleaned) -> [{"PATH", cleaned}]
            nil -> []
          end

        unset ++ path_entry
      else
        []
      end

    (base ++ extra_env)
    |> Enum.reverse()
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.reverse()
  end

  @doc false
  @spec child_wrapper() :: String.t()
  def child_wrapper do
    # Pure POSIX sh process-group supervisor that works without a TTY (dash/bash/macOS sh):
    # - Starts `"$@"` in its own session/process group (`pgid == $child`) via `setsid`
    #   (Linux) or `perl POSIX::setsid()` (macOS/Linux) or `python3 os.setsid()`,
    #   avoiding `set -m` which dash rejects without a controlling terminal.
    # - Watches the parent BEAM PID so abrupt exit from Ctrl-C (`+Bd`) or SIGKILL
    #   tears down the entire child process tree with bounded TERM -> KILL escalation.
    ~S"""
    ppid="$1"
    shift
    if command -v setsid >/dev/null 2>&1; then
      setsid "$@" </dev/null &
    elif command -v perl >/dev/null 2>&1; then
      perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV or exit 127' -- "$@" </dev/null &
    elif command -v python3 >/dev/null 2>&1; then
      python3 -c 'import os,sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' "$@" </dev/null &
    else
      "$@" </dev/null &
    fi
    child=$!
    kill_group() {
      sig="$1"
      kill "-$sig" -- -"$child" 2>/dev/null || kill "-$sig" -"$child" 2>/dev/null || kill "-$sig" "$child" 2>/dev/null
    }
    stop_tree() {
      trap '' TERM HUP INT
      kill_group TERM
      i=0
      while [ "$i" -lt 15 ] && kill -0 "$child" 2>/dev/null; do
        sleep 0.1
        i=$((i + 1))
      done
      kill_group KILL
    }
    trapped=0
    trap 'trapped=1; stop_tree' TERM HUP INT
    (
      trap '' HUP INT
      while kill -0 "$ppid" 2>/dev/null; do
        sleep 0.2
      done
      stop_tree
    ) </dev/null >/dev/null 2>&1 &
    watcher=$!
    while :; do
      trapped=0
      wait "$child"
      status=$?
      if [ "$trapped" -eq 1 ]; then
        continue
      fi
      break
    done
    kill "$watcher" 2>/dev/null
    exit "$status"
    """
  end

  defp burrito_clean_env_opts, do: clean_env_opts()

  defp port_os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} when is_integer(pid) -> pid
      _ -> nil
    end
  end

  defp install_signal_forwarder(nil), do: nil

  defp install_signal_forwarder(os_pid) do
    handler_id = {HelyxCLI.SignalForwarder, make_ref()}

    Enum.each([:sigterm, :sighup], fn sig ->
      try do
        :os.set_signal(sig, :handle)
      catch
        _, _ -> :ok
      end
    end)

    # Swap out default :erl_signal_handler so SIGTERM/SIGHUP do not trigger
    # immediate init:stop() before the child finishes shutting down.
    case :gen_event.swap_handler(
           :erl_signal_server,
           {:erl_signal_handler, :swap},
           {handler_id, os_pid}
         ) do
      :ok ->
        {:swapped, handler_id}

      _ ->
        case :gen_event.add_handler(:erl_signal_server, handler_id, os_pid) do
          :ok -> {:added, handler_id}
          _ -> nil
        end
    end
  catch
    _, _ -> nil
  end

  defp remove_signal_forwarder(nil), do: :ok

  defp remove_signal_forwarder({:swapped, handler_id}) do
    :gen_event.swap_handler(:erl_signal_server, {handler_id, :done}, {:erl_signal_handler, []})
  catch
    _, _ -> :ok
  end

  defp remove_signal_forwarder({:added, handler_id}) do
    :gen_event.delete_handler(:erl_signal_server, handler_id, :done)
  catch
    _, _ -> :ok
  end
end

defmodule HelyxCLI.SignalForwarder do
  @moduledoc false
  @behaviour :gen_event

  @impl true
  def init({os_pid, _prev}), do: {:ok, os_pid}
  def init(os_pid), do: {:ok, os_pid}

  @impl true
  def handle_event(signal, os_pid) when signal in [:sigterm, :sighup] do
    flag = if signal == :sigterm, do: "-TERM", else: "-HUP"
    _ = System.cmd("kill", [flag, Integer.to_string(os_pid)], stderr_to_stdout: true)
    {:ok, os_pid}
  end

  def handle_event(_other, os_pid), do: {:ok, os_pid}

  @impl true
  def handle_call(_req, os_pid), do: {:ok, :ok, os_pid}

  @impl true
  def handle_info(_msg, os_pid), do: {:ok, os_pid}
end
