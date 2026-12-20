defmodule CodingAgent.Serve do
  @moduledoc """
  `helyx serve`: Core with the plugins of the agent, `Helyx.Hub`,
  `Helyx.Push` (the push alerts of paired phones, in `push/` of the data
  folder), `Helyx.MobileBundle` (the signed bundles of the mobile app, in
  `mobile_bundles/`), and `Helyx.Transport.WebSocket` with the authority of
  the Hub, the push server, and the mobile bundles, up until the
  stop of the VM, which the OTP
  answer to SIGTERM starts; the launcher of the release sends SIGTERM for
  each signal that it catches. One server runs for each data
  folder, the sessions folder: it holds the lock `server.lock` there and
  writes `server.json` with mode 0600 when it is ready. The design is in
  `docs/features/serve.md`.

  While it runs, the server adds its push server to the env key
  `:notify_hook` of `helyx_plugins`, so `Helyx.Hook.Notify` sends the alerts
  of asks and turn ends to the paired phones; a `:notify_hook` that names a
  `:push` already, or is not a keyword list, stays as it is. The stop puts
  the key back as it was, except in the stop of the VM.

  `Helyx.Node.Registry` and the device-node tools are opt-in and off by
  default; set `config :coding_agent, device_nodes: true` to enable them.
  """

  import Bitwise

  alias Helyx.Session.Lock
  alias Helyx.Transport.WebSocket

  @wait_ms 5_000
  @poll_ms 100
  @connect_ms 5_000
  @max_file_bytes 4_096
  # Matches `provider_ms.idle` so a session unloads one idle period after closing its provider.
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
  Hub, the push server, the mobile bundles, the transport, or the lock ends
  while the server runs. The options are
  `:sessions_dir` (the data folder, an absolute path), `:model` (the
  default model ref), `:ip`, `:port`, and `:public` (`{ip, port, address}`
  for a second listener of the wire with TLS, the design in
  `docs/features/pairing.md`). The server runs under the supervisor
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
    # Route server output to the caller's IO device instead of the supervisor's group leader.
    Task.Supervisor.async_nolink(
      CodingAgent.Servers,
      fn ->
        Process.group_leader(self(), output)
        serve(opts)
      end,
      # Each shutdown step has its own timeout; a brutal kill would skip stopping Core.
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
    _ = Task.ignore(task)
    :ok
  end

  # Trap exits so crashes of Core/Hub/transport/lock or supervisor shutdown run ordered teardown.
  defp serve(opts) do
    Process.flag(:trap_exit, true)
    dir = Keyword.fetch!(opts, :sessions_dir)

    with :ok <- register(),
         :ok <- mkdir(dir),
         {:ok, lock} <- lock(dir, System.monotonic_time(:millisecond) + @wait_ms) do
      # Remove any stale server.json left by a killed server before writing ours.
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
  # Reject group/world-writable data folders so another user cannot swap `server.json`.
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

  # Retry locking on each poll in case a client only held the lock briefly to probe.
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

  # Confirm a live server via WS handshake since `server.json` may still be stale during startup.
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

  defp start_hub(lock, core, dir, opts, tls) do
    token = token()

    case Helyx.Hub.start_link(core: Helyx.Core, default_owner: "owner", server_token: token) do
      {:ok, hub} -> start_nodes(lock, hub, core, dir, opts, token, tls)
      {:error, reason} -> stop([core], lock, dir, hub_error(reason))
    end
  end

  defp start_nodes(lock, hub, core, dir, opts, token, tls) do
    if CodingAgent.device_nodes?() do
      case Helyx.Node.Registry.start_link() do
        {:ok, nodes} ->
          bind_hub(lock, hub, [nodes, core], dir, opts, token, tls)

        {:error, reason} ->
          stop(
            [hub, core],
            lock,
            dir,
            {:error, "could not start the node registry: " <> part_text(reason)}
          )
      end
    else
      bind_hub(lock, hub, [core], dir, opts, token, tls)
    end
  end

  defp bind_hub(lock, hub, rest, dir, opts, token, tls) do
    previous = Application.fetch_env(:helyx_plugins, :coordinator_hubs)
    hubs = Application.get_env(:helyx_plugins, :coordinator_hubs, %{})
    Application.put_env(:helyx_plugins, :coordinator_hubs, Map.put(hubs, Helyx.Core, hub))

    restore = fn -> restore_env(:coordinator_hubs, previous) end
    authorize(lock, [hub, restore | rest], dir, opts, token, tls)
  end

  defp authorize(lock, [hub | _] = parts, dir, opts, token, tls) do
    case authority(hub) do
      {:ok, authority} -> start_push(lock, parts, dir, opts, token, authority, tls)
      {:error, reason} -> stop(parts, lock, dir, hub_error(reason))
    end
  end

  defp start_push(lock, parts, dir, opts, token, authority, tls) do
    case Helyx.Push.start_link(dir: Path.join(dir, "push")) do
      {:ok, push} ->
        start_bundles(lock, [push | parts], dir, opts, token, authority, tls)

      {:error, reason} ->
        stop(parts, lock, dir, {:error, "could not start the push server: " <> part_text(reason)})
    end
  end

  defp start_bundles(lock, [push | _] = parts, dir, opts, token, authority, tls) do
    case Helyx.MobileBundle.start_link(dir: Path.join(dir, "mobile_bundles")) do
      {:ok, bundles} ->
        listen(lock, [bundles | parts], dir, opts, token, authority, tls, notify(push))

      {:error, reason} ->
        error = {:error, "could not start the mobile bundles: " <> part_text(reason)}
        stop(parts, lock, dir, error)
    end
  end

  defp part_text(reason) when is_atom(reason) do
    case :file.format_error(reason) do
      ~c"unknown POSIX error" ++ _ -> Helyx.Reason.text(reason)
      text -> to_string(text)
    end
  end

  defp part_text(reason), do: Helyx.Reason.text(reason)

  # Point `Helyx.Hook.Notify` at the push server; the result is the part that puts the env back.
  defp notify(push) do
    previous = Application.fetch_env(:helyx_plugins, :notify_hook)

    case previous do
      :error -> Application.put_env(:helyx_plugins, :notify_hook, push: push)
      {:ok, [_ | _] = before} -> keyword_notify(before, push)
      _other -> :ok
    end

    fn -> restore_env(:notify_hook, previous) end
  end

  defp keyword_notify(before, push) do
    if Keyword.keyword?(before) and not Keyword.has_key?(before, :push),
      do: Application.put_env(:helyx_plugins, :notify_hook, Keyword.put(before, :push, push))
  end

  # In the stop of the VM the application controller waits for this server, so a call to it
  # would never return; the env ends with the VM.
  defp restore_env(key, previous) do
    case {:init.get_status(), previous} do
      {{:stopping, _provided}, _} -> :ok
      {_, {:ok, value}} -> Application.put_env(:helyx_plugins, key, value)
      {_, :error} -> Application.delete_env(:helyx_plugins, key)
    end
  end

  defp authority(hub) do
    {:ok, Helyx.Hub.authority(hub)}
  catch
    kind, reason when kind in [:error, :exit] -> {:error, reason}
  end

  defp hub_error(reason), do: {:error, "could not start the Hub: " <> hub_text(reason)}

  defp hub_text({:invalid_option, :path}),
    do: "hub.db in the data folder is not a regular file, or it cannot be made"

  defp hub_text(:store_locked), do: "another process holds hub.db in the data folder"
  defp hub_text({:store_version, n}), do: "hub.db in the data folder has the version #{n}"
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

  defp listen(lock, [bundles, push, hub | _] = parts, dir, opts, token, authority, tls, notify) do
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
      pairing: hub,
      push: push,
      mobile_bundle: bundles
    ]

    case WebSocket.start_link(websocket) do
      {:ok, transport} ->
        port = WebSocket.port(transport)

        with :ok <- write_file(lock, dir, ip, port, token),
             :ok <- print("helyx: serving on " <> url(ip, port)) do
          wait(lock, [transport, notify | parts], dir)
        else
          error -> stop([transport, notify | parts], lock, dir, error)
        end

      {:error, reason} ->
        error = {:error, "could not listen on #{url(ip, port)}: " <> listen_error(reason)}
        stop([notify | parts], lock, dir, error)
    end
  end

  defp public_option(nil), do: nil
  defp public_option({ip, port, address}), do: [ip: ip, port: port, address: address]

  defp listen_error({{:shutdown, {:failed_to_start_child, :listener, reason}}, _child})
       when is_atom(reason),
       do: to_string(:inet.format_error(reason))

  defp listen_error(:pairing_required), do: "a public listener needs the Hub of the server"
  defp listen_error(reason), do: Helyx.Reason.text(reason)

  # Wrap the token in a closure so it never appears in stack traces or process state dumps.
  defp token do
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    fn -> token end
  end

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
  @spec url(:inet.ip_address(), :inet.port_number()) :: String.t()
  def url({_, _, _, _} = ip, port), do: "ws://#{:inet.ntoa(ip)}:#{port}"
  def url(ip, port), do: "ws://[#{:inet.ntoa(ip)}]:#{port}"

  defp print(line) do
    IO.puts(line)
  catch
    kind, _reason when kind in [:error, :exit] ->
      {:error, "could not print the address: the output is closed"}
  end

  defp wait(lock, parts, dir) do
    {:parent, supervisor} = Process.info(self(), :parent)
    watched = Map.new(for pid <- parts, is_pid(pid), do: {pid, true})

    result =
      receive do
        {:EXIT, ^lock, _reason} ->
          {:error, "the lock of the data folder is lost; the server stopped"}

        {:EXIT, pid, reason} when is_map_key(watched, pid) ->
          {:error, "the server stopped: " <> Helyx.Reason.text(reason)}

        {:EXIT, ^supervisor, _reason} ->
          :ok
      end

    stop(parts, lock, dir, result)
  end

  # Stop transport -> notify env -> bundles -> push -> Hub -> Core in reverse startup order, then
  # remove server.json via the lock holder (a no-op if the lock died, avoiding deleting a
  # successor's file), and release the lock.
  defp stop(parts, lock, dir, result) do
    Enum.each(parts, &stop_part/1)
    close_telemetry()
    _ = Lock.remove_file(lock, server_file(dir))
    Lock.release(lock)
    result
  end

  defp close_telemetry do
    Helyx.Telemetry.Recorder.close()
  catch
    :exit, _ -> :ok
  end

  defp stop_part(restore) when is_function(restore, 0), do: restore.()

  defp stop_part(pid) do
    Supervisor.stop(pid)
  catch
    :exit, _gone -> :ok
  end
end
