defmodule Helyx.Terminal do
  @moduledoc """
  An interactive shell in a pseudo-terminal, one process for each open session terminal.

  A small Python 3 helper (`terminal/pty.py`, standard library only) forks the shell into a
  new pty session and relays bytes over the port. Its life is tied to the port (ADR 0004):
  when the port closes, for any reason down to a `kill -9` of the VM, the helper sends HUP
  and TERM to the shell's process group and to the pty's foreground job, waits a grace
  period, and then sends KILL.

  Subscribers receive `{:terminal_output, terminal, chunk}` for each output chunk and one
  `{:terminal_exit, terminal, status}` when the shell ends. The process then stops.
  """

  use GenServer, restart: :temporary

  @helper_path Path.join(__DIR__, "terminal/pty.py")
  @external_resource @helper_path
  @helper File.read!(@helper_path)

  @grace_ms 500
  @max_cols 500
  @max_rows 200
  @max_bytes 8 * 1024 * 1024
  @max_lines 5_000

  @doc """
  Starts a terminal.

  Options: `:cwd` (required), `:shell` (default `$SHELL`, then `/bin/sh`), `:cols` (120),
  `:rows` (36), `:env` (a list of `{name, value}` strings, added to `TERM=xterm-256color`),
  and the scrollback caps `:max_bytes` (8 MiB) and `:max_lines` (5,000).
  Returns `{:error, :no_python3}` or `{:error, :enoent}` before it starts a process.
  """
  def start_link(opts) do
    cwd = Keyword.fetch!(opts, :cwd)

    cond do
      System.find_executable("python3") == nil -> {:error, :no_python3}
      not File.dir?(cwd) -> {:error, :enoent}
      true -> GenServer.start_link(__MODULE__, opts)
    end
  end

  @doc "Writes `data` to the shell's input."
  def write(terminal, data) when is_binary(data), do: GenServer.call(terminal, {:write, data})

  @doc "Sets the pty size, clamped to 1..#{@max_cols} columns and 1..#{@max_rows} rows."
  def resize(terminal, cols, rows) when is_integer(cols) and is_integer(rows),
    do: GenServer.call(terminal, {:resize, clamp(cols, @max_cols), clamp(rows, @max_rows)})

  @doc "Sends the output and the exit of the terminal to the caller until it unsubscribes or dies."
  def subscribe(terminal), do: GenServer.call(terminal, {:subscribe, self()})

  @doc "Stops the messages to the caller."
  def unsubscribe(terminal), do: GenServer.call(terminal, {:unsubscribe, self()})

  @doc "Returns the scrollback: the newest output, within the byte and line caps."
  def snapshot(terminal), do: GenServer.call(terminal, :snapshot)

  @doc """
  Ends the shell and its process group (HUP and TERM, a #{@grace_ms} ms grace, then KILL),
  and returns when they are gone. Returns `:ok` also when the terminal has already stopped.
  """
  def close(terminal) do
    GenServer.call(terminal, :close, @grace_ms + 5_000)
  catch
    :exit, {reason, _} when reason in [:noproc, :normal] -> :ok
  end

  @impl true
  def init(opts) do
    cols = clamp(Keyword.get(opts, :cols, 120), @max_cols)
    rows = clamp(Keyword.get(opts, :rows, 36), @max_rows)
    shell = opts[:shell] || System.get_env("SHELL") || "/bin/sh"
    env = [{"TERM", "xterm-256color"} | Keyword.get(opts, :env, [])]

    port =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary,
        :exit_status,
        {:packet, 4},
        {:cd, Keyword.fetch!(opts, :cwd)},
        {:env, for({name, value} <- env, do: {to_charlist(name), to_charlist(value)})},
        {:args, ["-c", @helper, shell, "#{cols}", "#{rows}", "#{@grace_ms}"]}
      ])

    {:ok,
     %{
       port: port,
       subscribers: %{},
       closers: [],
       chunks: :queue.new(),
       bytes: 0,
       lines: 0,
       max_bytes: Keyword.get(opts, :max_bytes, @max_bytes),
       max_lines: Keyword.get(opts, :max_lines, @max_lines)
     }}
  end

  @impl true
  def handle_call({:write, data}, _from, state) do
    Port.command(state.port, ["d", data])
    {:reply, :ok, state}
  end

  def handle_call({:resize, cols, rows}, _from, state) do
    Port.command(state.port, <<"r", cols::16, rows::16>>)
    {:reply, :ok, state}
  end

  def handle_call({:subscribe, pid}, _from, %{subscribers: subs} = state) do
    subs = Map.put_new_lazy(subs, pid, fn -> Process.monitor(pid) end)
    {:reply, :ok, %{state | subscribers: subs}}
  end

  def handle_call({:unsubscribe, pid}, _from, %{subscribers: subs} = state) do
    {ref, subs} = Map.pop(subs, pid)
    if ref, do: Process.demonitor(ref, [:flush])
    {:reply, :ok, %{state | subscribers: subs}}
  end

  def handle_call(:snapshot, _from, state) do
    text = state.chunks |> :queue.to_list() |> Enum.map(&elem(&1, 0)) |> IO.iodata_to_binary()
    {:reply, text, state}
  end

  def handle_call(:close, from, %{closers: closers} = state) do
    if closers == [], do: Port.command(state.port, "c")
    {:noreply, %{state | closers: [from | closers]}}
  end

  @impl true
  def handle_info({port, {:data, "o" <> chunk}}, %{port: port} = state) do
    broadcast(state, {:terminal_output, self(), chunk})
    {:noreply, append(state, chunk)}
  end

  def handle_info({port, {:data, <<"x", status::signed-32>>}}, %{port: port} = state),
    do: exit_with(state, status)

  # The helper ended without its exit frame, so it crashed: report its own status.
  def handle_info({port, {:exit_status, status}}, %{port: port} = state),
    do: exit_with(state, status)

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state),
    do: {:noreply, %{state | subscribers: Map.delete(state.subscribers, pid)}}

  defp exit_with(state, status) do
    broadcast(state, {:terminal_exit, self(), status})
    Enum.each(state.closers, &GenServer.reply(&1, :ok))
    {:stop, :normal, state}
  end

  defp broadcast(state, message),
    do: Enum.each(Map.keys(state.subscribers), &send(&1, message))

  defp append(state, chunk) do
    lines = newlines(chunk)

    trim(%{
      state
      | chunks: :queue.in({chunk, lines}, state.chunks),
        bytes: state.bytes + byte_size(chunk),
        lines: state.lines + lines
    })
  end

  # Drop whole chunks, oldest first, until the bytes fit. When only the line cap is
  # exceeded within the oldest chunk, drop its head up to a line end instead.
  defp trim(%{bytes: b, lines: l, max_bytes: mb, max_lines: ml} = state) when b <= mb and l <= ml,
    do: state

  defp trim(state) do
    {{:value, {chunk, lines}}, rest} = :queue.out(state.chunks)
    excess = state.lines - state.max_lines

    if state.bytes <= state.max_bytes and excess < lines do
      {pos, 1} = chunk |> :binary.matches("\n") |> Enum.at(excess - 1)
      tail = binary_part(chunk, pos + 1, byte_size(chunk) - pos - 1)

      %{
        state
        | chunks: :queue.in_r({tail, lines - excess}, rest),
          bytes: state.bytes - pos - 1,
          lines: state.max_lines
      }
    else
      trim(%{
        state
        | chunks: rest,
          bytes: state.bytes - byte_size(chunk),
          lines: state.lines - lines
      })
    end
  end

  defp newlines(chunk), do: chunk |> :binary.matches("\n") |> length()

  defp clamp(value, max), do: value |> max(1) |> min(max)
end
