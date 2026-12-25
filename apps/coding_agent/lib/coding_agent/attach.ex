defmodule CodingAgent.Attach do
  @moduledoc """
  The client side of `helyx serve`: finds the server of a data folder by its
  server file and its lock, or waits for one that the launcher or this VM
  starts, and connects to it over the wire (`Helyx.Client.Wire`). The rules
  are in `docs/features/tui-attach.md`.
  """

  import Bitwise

  alias CodingAgent.{Lock, Serve}
  alias Helyx.Client.Wire
  alias Helyx.Transport.WebSocket

  @poll_ms 100
  @connect_ms 5_000
  # Longer than `Serve.wait_ms/0` to allow VM + Core/Hub/transport boot under load.
  @start_ms 15_000

  @doc "The bound of the wait for a server that this client starts, in milliseconds."
  @spec start_ms() :: pos_integer()
  def start_ms, do: @start_ms

  @doc """
  Connects to the server of the data folder `dir`. Returns
  `{:ok, socket, reader}` after `welcome`, with the socket owned by the caller
  and the `Helyx.Client.Wire.Reader` state for `Helyx.Client.Wire.Connection.open/2`,
  `:none` when no server runs, or `{:error, text}` with one line. While the lock is
  held, a missing or invalid server file and a failed connect mean that the
  server is starting: the attempt runs again every #{@poll_ms} ms, and none
  starts after `CodingAgent.Serve.wait_ms/0`. The client never writes or
  removes the server file.
  """
  @spec connect(Path.t()) ::
          {:ok, :gen_tcp.socket(), Helyx.Client.Wire.Reader.t()} | :none | {:error, String.t()}
  def connect(dir) do
    with :ok <- folder(dir), do: attempt(dir, deadline(Serve.wait_ms()), :none)
  end

  @doc """
  Starts `helyx serve` for the data folder `dir` in the background with
  the launcher at the path `launcher`, then connects to it as
  `connect/1` does while a server starts; until the server takes the lock,
  a free lock means that it is starting too
  (`docs/features/tui-attach.md`, decision 10). The server runs in a
  session of its own, so no signal of the terminal reaches it, with stdin
  on `/dev/null` and its output added to `<dir>/server.log`, which must be
  a regular file or not there. Returns `{:ok, socket, reader}` or `{:error, text}`.
  """
  @spec start(Path.t(), Path.t()) ::
          {:ok, :gen_tcp.socket(), Helyx.Client.Wire.Reader.t()} | {:error, String.t()}
  def start(dir, launcher) do
    log = Path.join(dir, "server.log")
    free = {:starting, "the server did not start; see #{log}"}

    with :ok <- Serve.mkdir(dir),
         :ok <- spawn_server(launcher, log),
         do: attempt(dir, deadline(@start_ms), free)
  end

  @doc """
  Starts `helyx serve` for the data folder `dir` in this VM, with the
  default model `model` and a port of the loopback that the OS picks
  (`CodingAgent.Serve.start/2`), when no launcher is set, as for `mix
  helyx` (`docs/features/tui-attach.md`, decision 12). It connects to it
  as `start/2` does, then calls `fun` with `{:ok, socket, ws}` or `{:error,
  text}`, and stops the server when `fun` returns: `fun` runs the TUI. Neither
  the line of the address nor the log goes to the terminal, which the TUI
  owns: the log of the VM goes to `<dir>/tui.log` until the server stops
  (`CodingAgent.LogFile.run/2`). Returns the result of `fun`.
  """
  @spec serve(
          Path.t(),
          String.t(),
          ({:ok, :gen_tcp.socket(), term()} | {:error, String.t()} -> result)
        ) :: result
        when result: term()
  def serve(dir, model, fun) do
    case Serve.mkdir(dir) do
      :ok ->
        run_server(dir, model, fun)

      error ->
        fun.(error)
    end
  end

  defp run_server(dir, model, fun) do
    {:ok, output} = StringIO.open("")
    server = Serve.start([sessions_dir: dir, model: model, ip: {127, 0, 0, 1}, port: 0], output)

    try do
      fun.(attempt(dir, deadline(@start_ms), {:serving, server}))
    after
      Serve.stop(server)
      StringIO.close(output)
    end
  end

  defp deadline(ms), do: %{at: System.monotonic_time(:millisecond) + ms, ms: ms}

  # Detach `launcher serve` into its own session (or process group without `setsid`) so terminal signals skip it.
  @detach ~S"""
  if command -v setsid >/dev/null 2>&1; then
    setsid /bin/sh -c 'exec "$1" serve' helyx "$1" </dev/null >>"$2" 2>&1 &
  else
    set -m
    trap '' HUP
    /bin/sh -c 'exec "$1" serve' helyx "$1" </dev/null >>"$2" 2>&1 &
  fi
  """

  defp spawn_server(launcher, log) do
    with :ok <- prepare_log(log, CodingAgent.LogFile.max_bytes()) do
      env = [{"HELYX_SERVER_LOG", log}]

      case System.cmd("/bin/sh", ["-c", @detach, "helyx", launcher, log],
             stderr_to_stdout: true,
             env: env
           ) do
        {_out, 0} -> :ok
        {out, _status} -> {:error, "could not start a server: " <> String.trim(out)}
      end
    end
  end

  # Use `lstat` so a FIFO is rejected before open can block.
  defp prepare_log(log, cap) do
    case File.lstat(log) do
      {:ok, %File.Stat{type: :regular, size: size}} ->
        with :ok <- maybe_rotate(log, size, cap), do: open_log(log, false)

      {:error, :enoent} ->
        open_log(log, true)

      {:ok, %File.Stat{}} ->
        {:error, "could not start a server: #{log}: not a regular file"}

      {:error, reason} ->
        {:error, "could not start a server: #{log}: #{:file.format_error(reason)}"}
    end
  end

  defp maybe_rotate(log, size, cap) when size >= cap do
    case File.rename(log, log <> ".0") do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, "could not start a server: #{log}: #{:file.format_error(reason)}"}
    end
  end

  defp maybe_rotate(_log, _size, _cap), do: :ok

  defp open_log(log, new?) do
    case File.open(log, [:append, :raw, :binary]) do
      {:ok, fd} ->
        _ = File.close(fd)
        if new?, do: _ = File.chmod(log, 0o600)
        :ok

      {:error, reason} ->
        {:error, "could not start a server: #{log}: #{:file.format_error(reason)}"}
    end
  end

  # Refuse group/world-writable data folders so another user cannot spoof `server.json`.
  defp folder(dir) do
    case File.stat(dir) do
      {:ok, %File.Stat{type: :directory, mode: mode}} when (mode &&& 0o022) == 0 ->
        :ok

      {:ok, %File.Stat{type: :directory}} ->
        {:error, "other users can write the data folder #{dir}; run chmod go-w on it"}

      {:error, :enoent} ->
        :none

      {:ok, %File.Stat{}} ->
        {:error, "the data folder #{dir} is not a directory"}

      {:error, reason} ->
        {:error, "could not read the data folder #{dir}: #{:file.format_error(reason)}"}
    end
  end

  defp attempt(dir, wait, free) do
    case {test_lock(dir), free} do
      {true, _free} -> read(dir, wait, free)
      {false, :none} -> :none
      {false, {:starting, text}} -> again(dir, wait, free, text)
      {false, {:serving, task}} -> serving(dir, wait, free, Task.yield(task, 0))
      {error, _free} -> error
    end
  end

  defp serving(dir, wait, free, nil),
    do: again(dir, wait, free, "the server did not start")

  defp serving(_dir, _wait, _free, {:ok, {:error, text}}),
    do: {:error, "could not start a server: " <> text}

  defp serving(_dir, _wait, _free, {:ok, :ok}),
    do: {:error, "could not start a server: the server stopped"}

  defp serving(_dir, _wait, _free, {:exit, reason}),
    do: {:error, "could not start a server: " <> Helyx.Reason.text(reason)}

  defp read(dir, wait, free) do
    case Serve.read_file(dir) do
      {:ok, ip, port, token} when is_function(token) -> open(dir, wait, free, ip, port, token)
      {:ok, _ip, _port, nil} -> again(dir, wait, free, "the server file holds no token")
      :error -> again(dir, wait, free, "no valid server file")
    end
  end

  defp open(dir, wait, free, ip, port, token) do
    case Wire.connect(ip, port, token, @connect_ms) do
      {:ok, socket, ws} ->
        {:ok, socket, ws}

      {:error, {:refused, server}} ->
        {:error,
         "the server speaks protocol #{server}, this client speaks " <>
           "#{WebSocket.protocol()}; install the same build"}

      {:error, :broken} ->
        {:error,
         "could not attach to the server at #{Serve.url(ip, port)}: " <>
           "the server broke the wire contract"}

      {:error, text} ->
        again(dir, wait, free, text)
    end
  end

  defp again(dir, %{at: at, ms: ms} = wait, free, text) do
    Process.sleep(@poll_ms)

    if System.monotonic_time(:millisecond) < at,
      do: attempt(dir, wait, free),
      else: {:error, "could not attach to the server of #{dir} in #{ms} ms: #{text}"}
  end

  # Run `Lock.take/1` in a trap_exit task so its port and EXIT messages stay isolated.
  defp test_lock(dir) do
    task =
      Task.async(fn ->
        Process.flag(:trap_exit, true)

        case Lock.take(Path.join(dir, "server")) do
          {:ok, lock} ->
            Lock.release(lock)
            false

          {:error, :locked} ->
            true

          {:error, {:lock_failed, text}} ->
            {:error, "could not test the lock of the data folder: " <> text}
        end
      end)

    Task.await(task, :infinity)
  end
end
