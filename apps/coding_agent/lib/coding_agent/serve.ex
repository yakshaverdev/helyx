defmodule CodingAgent.Serve do
  @moduledoc """
  `helyx serve`: Core with the plugins of the agent, `Helyx.Hub`, and
  `Helyx.Transport.WebSocket` with the authority of the Hub, up until the
  stop of the VM, which the OTP
  answer to SIGTERM starts; the launcher of the release sends SIGTERM for
  each signal that it catches. One server runs for each data
  folder, the sessions folder: it holds the lock `server.lock` there and
  writes `server.json` with mode 0600 when it is ready. Core holds
  `core.lock` in the data folder too (`docs/features/session-lock.md`). The
  design is in `docs/features/serve.md`.
  """

  import Bitwise

  alias Helyx.Session.Lock
  alias Helyx.Transport.WebSocket

  # A second start takes the lock again, reads the server file of the
  # holder of the lock, and connects to it this long, once each poll: the
  # holder writes it when its listener is up.
  @wait_ms 5_000
  @poll_ms 100
  # The TCP connect and the handshake of one attempt, as in
  # `CodingAgent.Attach`.
  @connect_ms 5_000
  # The server file is about 150 bytes.
  @max_file_bytes 4_096
  # The idle stop of a session, the same value as the provider idle timer of
  # a session (`provider_ms.idle` in `Helyx.Session.Server.State`). A session
  # that closed its provider for idleness then has one more idle period of
  # the same length before it unloads, so the session that the idle close
  # left is the one that unloads next (docs/features/idle-unload.md).
  @idle_stop_ms 1_800_000

  @doc """
  The time with no work after which a session of `helyx serve` stops, in
  milliseconds: the value of the provider idle timer of a session. The
  reason and the rule are in `docs/features/idle-unload.md`.
  """
  @spec idle_stop_ms() :: pos_integer()
  def idle_stop_ms, do: @idle_stop_ms

  @doc """
  The bound of the wait of a second start for the server file and its
  handshake, in milliseconds: no attempt starts after it.
  """
  @spec wait_ms() :: pos_integer()
  def wait_ms, do: @wait_ms

  @doc "The bound of the read of the server file by a second start, in bytes."
  @spec max_file_bytes() :: pos_integer()
  def max_file_bytes, do: @max_file_bytes

  @doc """
  Runs the server until the stop of the VM, then returns `:ok`. Returns
  `{:error, text}` when a server runs in this VM already, when another
  server holds the data folder, when the start fails, or when Core, the
  Hub, the transport, or the lock ends while the server runs. The options are
  `:sessions_dir` (the data folder, an absolute path), `:model` (the
  default model ref), `:ip`, `:port`, and `:public` (`{ip, port, address}`
  for a second listener of the wire with TLS, the design in
  `docs/features/remote-hands.md`). The server runs under the supervisor
  `CodingAgent.Servers` of the application, so the stop of the VM
  (`init:stop/0`, the OTP answer to SIGTERM) stops it in order.
  """
  @spec run(keyword()) :: :ok | {:error, String.t()}
  def run(opts) do
    case Task.yield(start(opts, Process.group_leader()), :infinity) do
      {:ok, result} -> result
      {:exit, reason} -> {:error, Helyx.Reason.text(reason)}
    end
  end

  @doc """
  Starts the server as `run/1` does, with its output on the IO device
  `output`, and returns its Task, which the caller owns, with no wait:
  its result is the result of `run/1`. `stop/1` stops it.
  `CodingAgent.Attach.serve/3` runs it in the VM of the TUI when no
  launcher is set (`docs/features/tui-attach.md`, decision 12).
  """
  @spec start(keyword(), IO.device()) :: Task.t()
  def start(opts, output) do
    # A task of the supervisor prints where its supervisor prints, so the
    # serve process takes the device of the caller as its group leader.
    Task.Supervisor.async_nolink(
      CodingAgent.Servers,
      fn ->
        Process.group_leader(self(), output)
        serve(opts)
      end,
      # Each step of the stop has its own bound; a kill would skip the
      # stop of Core.
      shutdown: :infinity
    )
  end

  @doc """
  Stops the server of `start/2`, in order, as the stop of the VM does,
  and returns when it has ended. A server that ended already is left as
  it is.
  """
  @spec stop(Task.t()) :: :ok
  def stop(task) do
    _ = Task.Supervisor.terminate_child(CodingAgent.Servers, task.pid)
    # The monitor of the caller goes, and with it the reply of the Task.
    _ = Task.ignore(task)
    :ok
  end

  # The serve process traps exits: the end of Core, of the Hub, of the transport, or of
  # the port of the lock, and the stop of its supervisor, are messages of
  # its wait. Its name is the guard of one server in a VM, taken first and
  # held until the process ends, after its stop. The perl process that
  # holds the lock does every operation on `server.json`, so a server whose
  # lock ended does none (`Helyx.Session.Lock.write_file/3`).
  defp serve(opts) do
    Process.flag(:trap_exit, true)
    dir = Keyword.fetch!(opts, :sessions_dir)

    with :ok <- register(),
         :ok <- mkdir(dir),
         {:ok, lock} <- lock(dir, System.monotonic_time(:millisecond) + @wait_ms) do
      # The file of a server that was killed would pass for this one.
      case Lock.remove_file(lock, server_file(dir)) do
        {:error, text} ->
          Lock.release(lock)
          {:error, "could not remove the stale server file: " <> text}

        :ok ->
          telemetry(dir)
          start(lock, dir, opts)
      end
    end
  end

  # Only the process that holds the lock of the data folder opens the file,
  # so two servers never write one. Telemetry never stops a server: a line
  # says that it is off, and the server goes on.
  defp telemetry(dir) do
    case Helyx.Telemetry.Recorder.open(
           Path.join(dir, "telemetry.jsonl"),
           CodingAgent.LogFile.max_bytes()
         ) do
      :ok -> :ok
      {:error, reason} -> _ = print("helyx: telemetry is off: " <> telemetry_error(reason))
    end
  end

  defp telemetry_error(:not_regular), do: "is not a regular file"
  defp telemetry_error(reason), do: to_string(:file.format_error(reason))

  defp register do
    Process.register(self(), __MODULE__)
    :ok
  rescue
    ArgumentError -> {:error, "a server runs in this VM already"}
  end

  defp server_file(dir), do: Path.join(dir, "server.json")

  @doc false
  # The sessions folder gets mode 0700 when this makes it, as at a start.
  # Another user who can write the folder could replace the server file or
  # its temporary file, so such a folder is refused. A client that starts
  # a server makes the folder for its `server.log` (`CodingAgent.Attach`).
  @spec mkdir(Path.t()) :: :ok | {:error, String.t()}
  def mkdir(dir) do
    with :ok <- Helyx.Store.mkdir(dir),
         {:ok, %File.Stat{mode: mode}} when (mode &&& 0o022) == 0 <- File.stat(dir) do
      :ok
    else
      {:ok, %File.Stat{}} ->
        {:error, "other users can write the data folder #{dir}; run chmod go-w on it"}

      {:error, {:create_failed, reason}} ->
        folder_error(reason)

      {:error, reason} ->
        folder_error(reason)
    end
  end

  defp folder_error(reason),
    do: {:error, "could not make the data folder: #{:file.format_error(reason)}"}

  # A second start takes the lock again at each poll: the lock test of a
  # client holds it for a moment, and a start in that moment goes on when
  # the client lets it go (docs/features/tui-attach.md, decision 10).
  defp lock(dir, deadline) do
    case Lock.take(Path.join(dir, "server")) do
      {:ok, lock} ->
        {:ok, lock}

      {:error, :locked} ->
        running(dir, deadline)

      {:error, {:lock_failed, text}} ->
        {:error, "could not lock the data folder: " <> text}
    end
  end

  # The address of the server that holds the lock, or the lock when the
  # next take gets it. The server file is a
  # hint and the handshake with its token is the proof: from the `flock` of
  # a new server to its remove of a stale file, the file names a server
  # that was killed (#777). Any failure means that the server is starting.
  # The deadline is checked after the sleep, so no attempt starts past it.
  defp running(dir, deadline) do
    with {:ok, ip, port, token} when is_function(token) <- read_file(dir),
         {:ok, socket, _ws} <- Helyx.Client.Wire.connect(ip, port, token, @connect_ms) do
      :gen_tcp.close(socket)
      {:error, "a server runs for #{dir} at #{url(ip, port)}"}
    else
      _starting ->
        Process.sleep(@poll_ms)

        if System.monotonic_time(:millisecond) < deadline do
          lock(dir, deadline)
        else
          {:error, "a server holds the lock of #{dir} and gave no address in #{@wait_ms} ms"}
        end
    end
  end

  @doc false
  # The server file of the data folder `dir`, for a second start and for a
  # client (docs/features/tui-attach.md): `{:ok, ip, port, token}` or
  # `:error`. The disk is a boundary: the file is read up to its bound, and
  # only a parsed address and port reach a line. The token is in a closure,
  # or nil when the file holds no string token. `read_up_to/2` opens only a
  # regular file (accepted hole: a FIFO swapped in after its stat).
  @spec read_file(Path.t()) ::
          {:ok, :inet.ip_address(), 1..65_535, (-> String.t()) | nil} | :error
  def read_file(dir) do
    path = server_file(dir)

    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_file_bytes <-
           File.stat(path),
         {:ok, data} when byte_size(data) <= @max_file_bytes <- File.read(path),
         {:ok, %{"address" => text, "port" => port} = json}
         when is_binary(text) and port in 1..65_535 <- Helyx.JSON.decode(data),
         {:ok, ip} <- :inet.parse_address(String.to_charlist(text)) do
      {:ok, ip, port, token(json["token"])}
    else
      _ -> :error
    end
  end

  defp token(token) when is_binary(token), do: fn -> token end
  defp token(_other), do: nil

  # Each step that fails stops the steps before it. The TLS files of the
  # public listener come before Core, so a bad folder stops the start with
  # one line (`docs/features/remote-hands.md`, "Certificate").
  defp start(lock, dir, opts) do
    case tls_files(opts[:public], dir) do
      {:ok, tls} ->
        case start_core(dir, opts) do
          {:ok, core} -> start_hub(lock, core, dir, opts, tls)
          error -> stop([], lock, dir, error)
        end

      {:error, _text} = error ->
        stop([], lock, dir, error)
    end
  end

  defp tls_files(nil, _dir), do: {:ok, nil}

  defp tls_files(_public, dir) do
    case Helyx.Transport.WebSocket.TLS.ensure(dir) do
      {:ok, tls} ->
        {:ok, tls}

      {:error, reason} ->
        {:error, "could not make the TLS files of the public listener: " <> tls_text(reason)}
    end
  end

  # The one line of a TLS failure names the file (`docs/features/
  # remote-hands.md`, "Certificate").
  defp tls_text({:tls_folder, reason}),
    do: "the tls folder: " <> to_string(:file.format_error(reason))

  defp tls_text({:tls_file, path, reason}), do: "#{path}: " <> tls_reason(reason)

  defp tls_text(reason), do: Helyx.Reason.text(reason)

  defp tls_reason(reason) when is_atom(reason) do
    case :file.format_error(reason) do
      ~c"unknown POSIX error" -> Atom.to_string(reason)
      text -> to_string(text)
    end
  end

  # The Hub of the data folder, its store `hub.db` there, with the server
  # token of this start for the default owner (docs/features/hub.md,
  # decision 15).
  defp start_hub(lock, core, dir, opts, tls) do
    token = token()

    case Helyx.Hub.start_link(core: Helyx.Core, default_owner: "owner", server_token: token) do
      {:ok, hub} -> authorize(lock, [hub, core], dir, opts, token, tls)
      {:error, reason} -> stop([core], lock, dir, hub_error(reason))
    end
  end

  # The transport asks the Hub for its authority before it listens.
  defp authorize(lock, [hub | _] = parts, dir, opts, token, tls) do
    case authority(hub) do
      {:ok, authority} -> listen(lock, parts, dir, opts, token, authority, hub, tls)
      {:error, reason} -> stop(parts, lock, dir, hub_error(reason))
    end
  end

  # `Helyx.Hub.authority/1` raises when the Hub gives no answer.
  defp authority(hub) do
    {:ok, Helyx.Hub.authority(hub)}
  catch
    kind, reason when kind in [:error, :exit] -> {:error, reason}
  end

  defp hub_error(reason), do: {:error, "could not start the Hub: " <> hub_text(reason)}

  # The start errors of the store of `Helyx.Hub` with a fixed text; any
  # other, such as an exit of the authority call, as a term.
  defp hub_text({:invalid_option, :path}),
    do: "hub.db in the data folder is not a regular file, or it cannot be made"

  defp hub_text(:store_locked), do: "another process holds hub.db in the data folder"
  defp hub_text({:store_version, n}), do: "hub.db in the data folder has the version #{n}"
  # SQLite could not open or write the file: not a database, or no write.
  defp hub_text(:failed), do: "hub.db in the data folder cannot be opened as a store"
  defp hub_text(reason), do: Helyx.Reason.text(reason)

  defp start_core(dir, opts) do
    with {:error, reason} <-
           Helyx.Core.start_link(
             plugins: CodingAgent.plugins(),
             sessions_dir: dir,
             model: Keyword.fetch!(opts, :model),
             idle_stop_ms: idle_stop_ms()
           ),
         do: {:error, CodingAgent.error_text(reason)}
  end

  # `parts` are the parts that run, in their order of stop.
  defp listen(lock, parts, dir, opts, token, authority, hub, tls) do
    ip = Keyword.fetch!(opts, :ip)
    port = Keyword.fetch!(opts, :port)
    public = public_option(opts[:public])

    websocket = [
      core: Helyx.Core,
      ip: ip,
      port: port,
      authority: authority,
      public: public,
      tls: tls,
      pairing: hub
    ]

    case WebSocket.start_link(websocket) do
      {:ok, transport} ->
        port = WebSocket.port(transport)

        with :ok <- write_file(lock, dir, ip, port, token),
             :ok <- print("helyx: serving on " <> url(ip, port)) do
          wait(lock, [transport | parts], dir)
        else
          error -> stop([transport | parts], lock, dir, error)
        end

      {:error, reason} ->
        error = {:error, "could not listen on #{url(ip, port)}: " <> listen_error(reason)}
        stop(parts, lock, dir, error)
    end
  end

  # The second listener of the wire (`docs/features/remote-hands.md`,
  # "Public listener"): its address is the one a link carries.
  defp public_option(nil), do: nil
  defp public_option({ip, port, address}), do: [ip: ip, port: port, address: address]

  # The socket error of the listener, such as `:eaddrinuse`, in the start
  # error of the transport supervisor; any other error as a term.
  defp listen_error({{:shutdown, {:failed_to_start_child, :listener, reason}}, _child})
       when is_atom(reason),
       do: to_string(:inet.format_error(reason))

  defp listen_error(:pairing_required), do: "a public listener needs the Hub of the server"
  defp listen_error(reason), do: Helyx.Reason.text(reason)

  # The token of a start, in a closure: no frame, argument, or process
  # state holds it as a binary (docs/agents/review-checklist.md).
  defp token do
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    fn -> token end
  end

  # The holder of the lock writes the file with mode 0600 and a rename, so a
  # reader sees no partial file; the text with the token is made in the one
  # call that sends it.
  defp write_file(lock, dir, ip, port, token) do
    json = fn ->
      JSON.encode!(%{
        address: List.to_string(:inet.ntoa(ip)),
        port: port,
        token: token.(),
        protocol: WebSocket.protocol(),
        pid: String.to_integer(System.pid())
      })
    end

    with {:error, text} <- Lock.write_file(lock, server_file(dir), json),
         do: {:error, "could not write the server file: " <> text}
  end

  @doc false
  # The URL of a parsed address and a port, for a line.
  @spec url(:inet.ip_address(), :inet.port_number()) :: String.t()
  def url({_, _, _, _} = ip, port), do: "ws://#{:inet.ntoa(ip)}:#{port}"
  def url(ip, port), do: "ws://[#{:inet.ntoa(ip)}]:#{port}"

  # A closed output fails the print: the stop then runs, with an error.
  defp print(line) do
    IO.puts(line)
  catch
    kind, _reason when kind in [:error, :exit] ->
      {:error, "could not print the address: the output is closed"}
  end

  defp wait(lock, [transport, hub, core] = parts, dir) do
    {:parent, supervisor} = Process.info(self(), :parent)

    result =
      receive do
        # The file stays: the remove of the stop goes to an ended lock.
        {:EXIT, ^lock, _reason} ->
          {:error, "the lock of the data folder is lost; the server stopped"}

        {:EXIT, pid, reason} when pid in [core, hub, transport] ->
          {:error, "the server stopped: " <> Helyx.Reason.text(reason)}

        # The stop of the supervisor is the stop of the VM.
        {:EXIT, ^supervisor, _reason} ->
          :ok
      end

    stop(parts, lock, dir, result)
  end

  # The parts stop in order, the transport, then the Hub, then Core, so no
  # client is served while the Hub or Core stops, and no Hub call waits
  # while the Hub stops; a part that ended already is skipped. Then the
  # telemetry file closes, then the holder of the lock removes the file,
  # which a lock that ended does not do, since the file can be the file of
  # the next server, and the lock goes last.
  defp stop(parts, lock, dir, result) do
    Enum.each(parts, &stop_supervisor/1)
    close_telemetry()
    _ = Lock.remove_file(lock, server_file(dir))
    Lock.release(lock)
    result
  end

  # A recorder that ended already has nothing to close.
  defp close_telemetry do
    Helyx.Telemetry.Recorder.close()
  catch
    :exit, _ -> :ok
  end

  # Each part stops with the bound of its own stop, with no kill: Core
  # stops only after the last connection (docs/features/serve.md, Bounds).
  defp stop_supervisor(pid) do
    Supervisor.stop(pid)
  catch
    :exit, _gone -> :ok
  end
end
