defmodule Helyx.Watchdog do
  @moduledoc false
  # Runs a command in its own process group under the native `priv/helyx_watchdog` helper.

  import Bitwise

  alias Helyx.Watchdog.Mask

  @grace_ms 500

  @doc false
  def grace_ms, do: @grace_ms

  @stdin_max_bytes 16 * 1024 * 1024

  @doc false
  def stdin_max_bytes, do: @stdin_max_bytes

  @reason_max_bytes 2_000

  @doc false
  def reason_max_bytes, do: @reason_max_bytes

  @doc false
  def executable do
    path = Application.app_dir(:helyx_plugins, "priv/helyx_watchdog")

    case File.stat(path) do
      {:ok, %{type: :regular, mode: mode}} when band(mode, 0o111) != 0 ->
        {:ok, path}

      _other ->
        {:error, "helyx_watchdog executable not found at #{path}"}
    end
  end

  @doc false
  def check do
    with {:ok, _path} <- executable(), do: :ok
  end

  @doc false
  def run(argv, cwd, limit_ms, opts \\ []) do
    deadline = System.monotonic_time(:millisecond) + limit_ms
    hold = Keyword.get(opts, :hold, true)
    {init, push} = accumulator(opts)

    start_opts =
      [deadline: deadline] ++ Keyword.take(opts, [:hold, :env, :unset, :grace_ms, :watchdog_exe])

    case start(argv, cwd, nil, start_opts) do
      {:error, reason} ->
        {:error, reason}

      {:started, port, pre, handles} ->
        try do
          case collect(port, push.(init, pre), deadline, push) do
            {:exit, acc, status} ->
              if not hold, do: release_group(handles, :deliver)
              {:ok, acc, status}

            {:timeout, acc} ->
              {:timeout, cancel(port, handles, acc, push)}
          end
        after
          close(port)
          flush_port(port)
        end
    end
  end

  # Check the deadline before receiving so queued port output cannot starve the timeout.
  @doc false
  def collect(port, acc, deadline, push) do
    case deadline - System.monotonic_time(:millisecond) do
      left when left <= 0 ->
        {:timeout, acc}

      left ->
        receive do
          {^port, {:data, data}} -> collect(port, push.(acc, data), deadline, push)
          {^port, {:exit_status, status}} -> {:exit, acc, status}
        after
          left -> {:timeout, acc}
        end
    end
  end

  # Drain output concurrently with group release so TERM-trap output is bounded instead of piling up in the mailbox.
  @doc false
  def cancel(port, handles, acc, push) do
    deadline = System.monotonic_time(:millisecond) + Helyx.Watchdog.Group.max_cancel_ms()
    release = Task.async(fn -> Helyx.Watchdog.Group.release(handles, :cancel, deadline) end)

    acc =
      case collect(port, acc, deadline, push) do
        {:exit, acc, _status} ->
          acc

        {:timeout, acc} ->
          close(port)
          acc
      end

    left = max(deadline - System.monotonic_time(:millisecond), 0)
    _held = Task.yield(release, left) || Task.shutdown(release, :brutal_kill)
    acc
  end

  defp accumulator(opts) do
    case Keyword.fetch(opts, :into) do
      {:ok, {init, push}} ->
        {init, push}

      :error ->
        keep = Keyword.get(opts, :keep, {:tail, 8_192})
        {"", &keep(&1, &2, keep)}
    end
  end

  defp keep(out, data, {:tail, cap}) when byte_size(out) + byte_size(data) <= cap,
    do: out <> data

  defp keep(out, data, {:tail, cap}) do
    all = out <> data
    binary_part(all, byte_size(all) - cap, cap)
  end

  defp keep(out, _data, {:head, cap}) when byte_size(out) >= cap, do: out

  defp keep(out, data, {:head, cap}),
    do: binary_part(out <> data, 0, min(byte_size(out) + byte_size(data), cap))

  defp release_group(handles, mode) do
    deadline = System.monotonic_time(:millisecond) + Helyx.Watchdog.Group.max_cancel_ms()
    _held = Helyx.Watchdog.Group.release(handles, mode, deadline)
    :ok
  rescue
    ErlangError -> :ok
  end

  defp flush_port(port) do
    receive do
      {^port, _} -> flush_port(port)
    after
      0 -> :ok
    end
  end

  @doc false
  def start(argv, cwd, input, opts \\ []) do
    with {:ok, exe} <- resolve_exe(opts) do
      nonce = random_word()
      grace = Keyword.get(opts, :grace_ms, @grace_ms)
      env = Keyword.get(opts, :env, [])
      unset = for name <- Keyword.get(opts, :unset, []), do: {to_charlist(name), false}
      options = port_options(argv, cwd, nonce, feed(input), grace)
      env = for({name, value} <- env, do: {to_charlist(name), chars(value)})
      options = [{:env, unset ++ env} | options]
      port = Port.open({:spawn_executable, exe}, options)
      values = opts |> Keyword.get(:env, []) |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
      handshake(port, nonce, values, Keyword.get(opts, :deadline), Keyword.get(opts, :hold, true))
    end
  end

  defp resolve_exe(opts) do
    case Keyword.fetch(opts, :watchdog_exe) do
      {:ok, exe} when is_binary(exe) -> {:ok, exe}
      {:ok, _other} -> {:error, "helyx_watchdog executable not found"}
      :error -> executable()
    end
  end

  @late "the watchdog gave no marker before the deadline"

  # Under a latin1 locale, pass raw UTF-8 bytes as byte-chars so Port.open preserves them.
  defp chars(value) do
    if :file.native_name_encoding() == :utf8,
      do: String.to_charlist(value),
      else: :binary.bin_to_list(value)
  end

  # `hold: false` leaves the handles with the caller, which has no tool hands and releases them itself.
  defp handshake(port, nonce, values, deadline, hold?) do
    # Hold the watchdog as `:watchdog` so release waits for it to reap the command before KILLing it.
    watchdog =
      case Port.info(port, :os_pid) do
        {:os_pid, os_pid} ->
          handle = {:watchdog, os_pid, Helyx.Watchdog.Group.record()}
          hold(handle, hold?)
          [handle]

        nil ->
          []
      end

    case read_marker(port, nonce, "", "", deadline) do
      :deadline ->
        let_go(port, watchdog, hold?)
        {:error, @late}

      {:not_started, acc} ->
        case read_to_exit(port, acc, deadline) do
          :deadline ->
            let_go(port, watchdog, hold?)
            {:error, @late}

          reason ->
            let_go(port, watchdog, hold?)
            {:error, Helyx.Text.cap(Mask.mask(reason, values), @reason_max_bytes, :tail)}
        end

      {:no_marker, text} ->
        let_go(port, watchdog, hold?)
        reason = "the watchdog gave no marker: " <> preamble(text, values)
        {:error, Helyx.Text.cap(reason, @reason_max_bytes, :head)}

      {group, pre} ->
        handle = {:command, group, Helyx.Watchdog.Group.record()}
        hold(handle, hold?)
        go(port, pre, [handle | watchdog], deadline)
    end
  end

  defp hold(handle, true), do: Helyx.Tool.hold(handle)
  defp hold(_handle, false), do: :ok

  # Skip the go-ahead write if the deadline passed while holding the command group.
  defp go(port, pre, handles, deadline) do
    if deadline != nil and System.monotonic_time(:millisecond) >= deadline do
      close(port)
      {:error, @late}
    else
      write(port, "\n")
      {:started, port, pre, handles}
    end
  end

  @gone_ms 100

  # Failed starts return no handles, so release and unhold the watchdog if confirmed gone.
  defp let_go(port, watchdog, hold?) do
    close(port)
    gone = watchdog -- release(watchdog)
    if hold? and gone != [], do: Helyx.Tool.unhold(gone)
  end

  defp release(watchdog) do
    Helyx.Watchdog.Group.release(
      watchdog,
      :deliver,
      System.monotonic_time(:millisecond) + @gone_ms
    )
  rescue
    ErlangError -> watchdog
  end

  # Drain until port exit because pipe reads can split the watchdog's error write (e.g. 512 B on macOS).
  defp read_to_exit(port, acc, deadline) do
    receive do
      {^port, {:data, data}} -> read_to_exit(port, acc <> data, deadline)
      {^port, {:exit_status, _status}} -> acc
    after
      wait_ms(deadline) -> :deadline
    end
  end

  defp wait_ms(nil), do: :infinity
  defp wait_ms(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  @doc false
  def launcher(argv, cwd, nonce, feed, grace_ms \\ @grace_ms) do
    # Let the watchdog chdir to `cwd` (no `:cd` port option) so failures report a clean error.
    path =
      case executable() do
        {:ok, exe} -> exe
        {:error, _} -> nil
      end

    {path, port_options(argv, cwd, nonce, feed, grace_ms)}
  end

  defp port_options(argv, cwd, nonce, feed, grace_ms) do
    [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      {:args,
       [
         nonce,
         Integer.to_string(feed),
         cwd,
         Integer.to_string(grace_ms),
         Integer.to_string(@stdin_max_bytes)
       ] ++ argv}
    ]
  end

  defp random_word, do: Base.encode16(:crypto.strong_rand_bytes(8))

  defp feed(nil), do: -1
  defp feed(:open), do: -2

  @doc false
  # Swallow ArgumentError when the port is already closed; its exit_status remains in the mailbox.
  def write(port, data) do
    Port.command(port, data)
  rescue
    ArgumentError -> false
  end

  @doc false
  def close(port) do
    Port.close(port)
  rescue
    ArgumentError -> false
  end

  @max_preamble_bytes 4096

  @doc false
  def read_marker(port, nonce, pre, acc, deadline \\ nil) do
    case String.split(acc, "\n", parts: 2) do
      [line, rest] when byte_size(pre) + byte_size(line) < @max_preamble_bytes ->
        case parse_marker(line, nonce) do
          nil -> read_marker(port, nonce, pre <> line <> "\n", rest, deadline)
          marker -> {marker, pre <> rest}
        end

      [_] when byte_size(pre) + byte_size(acc) < @max_preamble_bytes ->
        receive do
          {^port, {:data, data}} -> read_marker(port, nonce, pre, acc <> data, deadline)
          {^port, {:exit_status, _status}} -> {:no_marker, pre <> acc}
        after
          wait_ms(deadline) -> :deadline
        end

      _ ->
        {:no_marker, pre <> acc}
    end
  end

  # Suppress truncated preamble when `:env` was set because a secret may be split across the cut.
  defp preamble(text, [_ | _]) when byte_size(text) >= @max_preamble_bytes,
    do: "the watchdog wrote #{@max_preamble_bytes} bytes or more, not shown"

  defp preamble(text, values), do: Mask.mask(text, values)

  # Reject group <= 1 (`kill -- -1` signals all user processes); 0 means watchdog failed to start.
  defp parse_marker(line, nonce) do
    with [^nonce, number] <- String.split(line, " "),
         {number, ""} <- Integer.parse(number) do
      case number do
        0 -> :not_started
        group when group > 1 -> group
        _ -> nil
      end
    else
      _ -> nil
    end
  end
end
