defmodule Helyx.Client.Wire.Connection do
  @moduledoc """
  The wire session of a client of the server: one process that owns the socket
  of `Helyx.Client.Wire.connect/4` after `welcome`, sends requests and matches
  their replies by id, decodes each frame with the bounds and schema of the
  wire, turns subscription events into `Helyx.Event` structs, sends acks, and
  answers pings.

  The process that calls `open/1` owns the connection, which ends with it; `take/1` makes another
  process the owner. The owner gets the events of its subscriptions as a client in the node gets
  them: `{:helyx_event, sub, event}` for each event, then `{:helyx_end, sub, reason}` at the end
  of the session, with `reason` `:stopped` or `:crashed`. It passes each event that it applied to
  `ack/3`. The connection ends with `{:shutdown, :broken}` at a frame that the contract does not
  allow, and with `{:shutdown, {:closed, code}}` when the server closes it, `code` nil for a
  close with no code.

  An operation gives the result of the Core call of the server, or `{:error, code}` with the error
  code of the wire as an atom; for `invalid_model_ref`, `unknown_provider`, and `start_failed`,
  `{code, text}`. It waits for its reply at most the server deadline under a Hub plus `@margin_ms`
  from when the connection takes it (including writer wait), then returns `{:error, :timeout}`
  and drops any late reply; `start` and `resume` wait while the connection lives. At most 16
  requests wait for a reply (including late ones) and at most 16 request frames wait for the
  writer; excess requests return `{:error, :busy}` without sending. After the connection ends,
  operations return `{:error, :closed}`. Requests exceeding the server bound return
  `{:error, :too_large}` without sending; an uncarriable sub id is not acked and detaches locally.
  """

  use GenServer

  alias Helyx.Client.Wire
  alias Helyx.Client.Wire.{Decode, Reader, Subscriptions, Writer}
  alias Helyx.Event
  alias Helyx.Session.Snapshot
  alias Helyx.Sessions.Summary
  alias Helyx.Transport.WebSocket.{Frame, Ops}

  # Margin above server deadline for slot wait, encoding, and two Hub calls.
  @margin_ms 5_000 + 2 * 5_000
  @max_waiting 16

  @type error :: atom() | {atom(), String.t()}

  @typedoc "One session of `list_live/1`, as `Helyx.Sessions.Live` of the server."
  @type live :: %{
          id: String.t(),
          instance_id: String.t(),
          cwd: String.t() | nil,
          model: String.t(),
          status: :idle | :running
        }

  @doc "Starts the connection on `socket` and the WebSocket state of `Helyx.Client.Wire.connect/4`. Returns the connection and the caller's monitor of it."
  @spec open(:gen_tcp.socket(), term()) :: {:ok, pid(), reference()}
  def open(socket, ws) do
    {:ok, conn} = GenServer.start(__MODULE__, {self(), socket, ws})
    ref = Process.monitor(conn)
    :ok = :gen_tcp.controlling_process(socket, conn)
    send(conn, :read)
    {:ok, conn, ref}
  end

  @doc """
  Makes the caller the owner of `conn` in place of the process that opened
  it: a process that did not exist at `open/1`, such as the TUI, which
  starts in its `start_link`. Returns the caller's monitor of it.
  """
  @spec take(pid()) :: reference()
  def take(conn) do
    ref = Process.monitor(conn)
    _ = call(conn, :take)
    ref
  end

  @doc """
  Subscribes to `session` with `answers: true`; `sub` names the
  subscription. With `after: %{instance_id: id, seq: seq}` of the last
  event that the owner applied, the server answers with the events after
  it, `{:replay, events}`, or with a snapshot; with no `after`, a replay
  is a contract break.
  """
  @spec subscribe(pid(), String.t(), after: %{instance_id: String.t(), seq: non_neg_integer()}) ::
          {:ok, Snapshot.t() | {:replay, [Event.t()]}, String.t()} | {:error, error()}
  def subscribe(conn, session, opts \\ []) do
    params = Map.merge(params(opts), %{"session" => session, "answers" => true})
    request(conn, "subscribe", params)
  end

  @doc """
  Acks the events of `sub` up to `event`, which the owner applied. As
  `Helyx.Session.ack/2` with an event, it acks only each 1,024th `seq`.
  """
  @spec ack(pid(), String.t(), Event.t()) :: :ok
  def ack(conn, sub, %Event{seq: seq}) do
    if rem(seq, 1_024) == 0, do: send(conn, {:ack, sub, seq})
    :ok
  end

  @doc "Starts a session with `cwd:` and an optional `model:`; gives its id."
  @spec start(pid(), keyword()) :: {:ok, String.t()} | {:error, error()}
  def start(conn, opts), do: request(conn, "start", params(opts))

  @doc "Resumes the session `id:`, or the newest one of `cwd:`; gives its id."
  @spec resume(pid(), [id: String.t()] | [cwd: String.t()]) ::
          {:ok, String.t()} | {:error, error()}
  def resume(conn, opts), do: request(conn, "resume", params(opts))

  @doc "A page of the saved sessions, with the options `cwd`, `after`, and `limit`."
  @spec list_saved(pid(), keyword()) ::
          {:ok, [Summary.t()], String.t() | nil} | {:error, error()}
  def list_saved(conn, opts \\ []), do: request(conn, "sessions.saved", params(opts))

  @doc "The sessions that run in the server, as `Helyx.Sessions.list_live/1`."
  @spec list_live(pid()) :: {:ok, [live()]} | {:error, error()}
  def list_live(conn), do: request(conn, "sessions.live", %{})

  @doc "Makes a pairing link for a peer of the public listener: `{link, expires_ms}`."
  @spec pair(pid(), String.t(), String.t()) ::
          {:ok, %{String.t() => term()}} | {:error, error()}
  def pair(conn, kind, name), do: request(conn, "pair.create", %{"kind" => kind, "name" => name})

  @doc "Sends `text` to `session` as its prompt, as `Helyx.Session.prompt/2`."
  @spec prompt(pid(), String.t(), String.t()) :: :ok | {:error, error()}
  def prompt(conn, session, text), do: text_request(conn, "prompt", session, text)

  @doc "Stops `session`, as `Helyx.Sessions.stop/1`."
  @spec stop(pid(), String.t()) :: :ok | {:error, error()}
  def stop(conn, session), do: request(conn, "stop", %{"session" => session})

  @doc "Sends `text` to `session` as a steer, as `Helyx.Session.steer/2`."
  @spec steer(pid(), String.t(), String.t()) :: :ok | {:error, error()}
  def steer(conn, session, text), do: text_request(conn, "steer", session, text)

  @doc "Sends `text` to `session` as a follow-up, as `Helyx.Session.follow_up/2`."
  @spec follow_up(pid(), String.t(), String.t()) :: :ok | {:error, error()}
  def follow_up(conn, session, text), do: text_request(conn, "follow_up", session, text)

  @doc "Compacts `session` with the instructions `text`, as `Helyx.Session.compact/2`."
  @spec compact(pid(), String.t(), String.t()) :: :ok | {:error, error()}
  def compact(conn, session, text), do: text_request(conn, "compact", session, text)

  @doc "Aborts the turn of `session`, as `Helyx.Session.abort/1`."
  @spec abort(pid(), String.t()) :: :ok | {:error, error()}
  def abort(conn, session), do: request(conn, "abort", %{"session" => session})

  @doc "Ends the subscription `sub`; the session runs on."
  @spec unsubscribe(pid(), String.t()) :: :ok | {:error, error()}
  def unsubscribe(conn, sub), do: call(conn, {:unsubscribe, sub})

  @doc "Sets the model of the next turn of `session`, as `Helyx.Session.set_model/2`."
  @spec set_model(pid(), String.t(), String.t()) :: :ok | {:error, error()}
  def set_model(conn, session, model),
    do: request(conn, "set_model", %{"session" => session, "model" => model})

  @doc "Answers the ask `ask_id` of `session`, as `Helyx.Session.answer/3`."
  @spec answer(pid(), String.t(), String.t(), map()) :: :ok | {:error, error()}
  def answer(conn, session, ask_id, answer),
    do: request(conn, "answer", %{"session" => session, "ask_id" => ask_id, "answer" => answer})

  defp text_request(conn, op, session, text),
    do: request(conn, op, %{"session" => session, "text" => text})

  defp params(opts), do: Map.new(opts, fn {key, value} -> {Atom.to_string(key), value} end)

  defp request(conn, op, params) do
    if Wire.fits?(op, params), do: call(conn, {:request, op, params}), else: {:error, :too_large}
  end

  defp call(conn, message) do
    GenServer.call(conn, message, :infinity)
  catch
    :exit, _ended -> {:error, :closed}
  end

  @impl true
  def init({owner, socket, {ws, %Reader{} = reader}}),
    do: init_state(owner, socket, ws, reader)

  def init({owner, socket, ws}),
    do: init_state(owner, socket, ws, Reader.new())

  defp init_state(owner, socket, ws, reader) do
    {:ok,
     %{
       owner: owner,
       monitor: Process.monitor(owner),
       socket: socket,
       writer: Writer.start_link(socket, ws),
       reader: reader,
       unwritten: 0,
       control: :idle,
       pong: nil,
       next: 1,
       waiting: %{},
       replays: MapSet.new(),
       subs: Subscriptions.new()
     }}
  end

  @impl true
  def handle_call({:request, _op, _params}, _from, state)
      when map_size(state.waiting) >= @max_waiting or state.unwritten >= @max_waiting,
      do: {:reply, {:error, :busy}, state}

  def handle_call({:request, op, params}, from, state),
    do: start_request(state, op, params, op, from)

  def handle_call({:unsubscribe, sub}, from, state) do
    case Subscriptions.detach(state.subs, sub) do
      {:ok, _op}
      when map_size(state.waiting) >= @max_waiting or state.unwritten >= @max_waiting ->
        {:reply, {:error, :busy}, state}

      {:ok, op} ->
        start_request(state, "unsubscribe", %{"sub" => sub}, op, from)

      {:dropped, subs} ->
        {:reply, :ok, %{state | subs: subs}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:take, {owner, _tag}, state) do
    Process.demonitor(state.monitor, [:flush])
    {:reply, :ok, %{state | owner: owner, monitor: Process.monitor(owner)}}
  end

  @impl true
  def handle_info(:read, state), do: active(state)

  def handle_info({:tcp, socket, data}, %{socket: socket} = state) do
    case Reader.read(state.reader, data) do
      {:ok, messages, reader} ->
        messages(messages, %{state | reader: reader})

      {:partial, messages, reader} ->
        messages(messages ++ [:broken], %{state | reader: reader})

      :broken ->
        broken(state)
    end
  end

  def handle_info({:tcp_closed, socket}, %{socket: socket} = state), do: closed(nil, state)

  def handle_info({:tcp_error, socket, _reason}, %{socket: socket} = state),
    do: closed(nil, state)

  def handle_info({:deadline, id}, state) do
    case state.waiting do
      %{^id => {op, {from, _timer}}} ->
        GenServer.reply(from, {:error, :timeout})
        {:noreply, put_in(state.waiting[id], {op, :late})}

      _answered_or_late ->
        {:noreply, state}
    end
  end

  def handle_info({:ack, sub, seq}, state) do
    if Subscriptions.live?(state.subs, sub),
      do: control(%{state | subs: Subscriptions.ack(state.subs, sub, seq)}),
      else: {:noreply, state}
  end

  def handle_info(:written, state), do: {:noreply, %{state | unwritten: state.unwritten - 1}}

  def handle_info(:sent, state), do: control(%{state | control: :idle})

  # `:gen_tcp` drops unread bytes on send failure, so close without a code.
  def handle_info(:write_failed, state), do: closed(nil, state)

  def handle_info({:DOWN, _ref, :process, owner, _reason}, %{owner: owner} = state),
    do: {:stop, :normal, state}

  defp messages([], state), do: active(state)

  defp messages([message | rest], state) do
    case message(message, state) do
      {:noreply, state} -> messages(rest, state)
      stop -> stop
    end
  end

  defp active(state) do
    case :inet.setopts(state.socket, active: :once) do
      :ok -> {:noreply, state}
      {:error, _closed} -> closed(nil, state)
    end
  end

  defp message({:ping, payload}, state), do: control(%{state | pong: payload})

  defp message({:close, code, _reason}, state), do: closed(code, state)
  defp message(:broken, state), do: broken(state)

  defp message({:text, text}, state) do
    case Frame.decode(text, :outbound) do
      {:frame, frame} -> frame(frame, state)
      {:close, _code} -> broken(state)
    end
  end

  defp frame(%{"type" => "res", "id" => id} = res, state) when is_map_key(state.waiting, id) do
    {{op, caller}, waiting} = Map.pop(state.waiting, id)
    replay? = MapSet.member?(state.replays, id)
    state = %{state | waiting: waiting, replays: MapSet.delete(state.replays, id)}

    case Decode.result(op, res) do
      {:ok, {:ok, {:replay, _events}, _sub}} when not replay? -> broken(state)
      {:ok, result} -> reply(caller, op, result, state)
      :error -> broken(state)
    end
  end

  defp frame(%{"type" => "event", "sub" => sub, "event" => event}, state) do
    case Subscriptions.event(state.subs, state.owner, sub, Decode.event(event)) do
      {:ok, subs} -> {:noreply, %{state | subs: subs}}
      :broken -> broken(state)
    end
  end

  defp frame(%{"type" => "session_end", "sub" => sub, "reason" => reason}, state)
       when reason in ["stopped", "crashed"] do
    case Subscriptions.ended(state.subs, state.owner, sub, reason) do
      {:ok, subs} -> {:noreply, %{state | subs: subs}}
      :broken -> broken(state)
    end
  end

  defp frame(_frame, state), do: broken(state)

  defp reply(caller, op, result, state) do
    case Subscriptions.reply(state.subs, caller, op, result) do
      {:next, subs} ->
        reply_caller(caller, result, %{state | subs: subs})

      {ended, subs} when ended in [:detached, :dropped] ->
        {:noreply, %{state | subs: subs}}

      :broken ->
        broken(state)
    end
  end

  defp reply_caller(:late, _result, state), do: {:noreply, state}

  defp reply_caller({from, timer}, result, state) do
    if timer, do: Process.cancel_timer(timer)
    GenServer.reply(from, result)
    {:noreply, state}
  end

  defp arm(_id, :infinity), do: nil
  defp arm(id, ms), do: Process.send_after(self(), {:deadline, id}, ms + @margin_ms)

  defp register(state, id, op, caller),
    do: %{state | next: state.next + 1, waiting: Map.put(state.waiting, id, {op, caller})}

  defp start_request(state, op, params, pending, from) do
    id = Integer.to_string(state.next)
    state = if params["after"], do: update_in(state.replays, &MapSet.put(&1, id)), else: state
    timer = arm(id, Ops.deadline(op, true))
    write_request(register(state, id, pending, {from, timer}), id, op, params)
  end

  defp write_request(state, id, op, params) do
    Writer.write(
      state.writer,
      [%{"type" => "req", "id" => id, "op" => op, "params" => params}],
      :written
    )

    {:noreply, %{state | unwritten: state.unwritten + 1}}
  end

  # Keep at most one in-flight pong/ack batch so fast pings/events cannot grow the writer queue.
  defp control(%{control: :idle} = state) do
    {acks, subs} = Subscriptions.take_acks(state.subs)
    pong = if state.pong, do: [{:pong, state.pong}], else: []

    if acks == [] and pong == [] do
      {:noreply, %{state | subs: subs}}
    else
      Writer.write(state.writer, acks ++ pong, :sent)
      {:noreply, %{state | subs: subs, control: :waiting, pong: nil}}
    end
  end

  defp control(state), do: {:noreply, state}

  # Unlink before killing so normal shutdown does not propagate `:killed` back.
  @impl true
  def terminate(_reason, state), do: state.writer |> tap(&Process.unlink/1) |> Process.exit(:kill)

  defp broken(state), do: {:stop, {:shutdown, :broken}, state}
  defp closed(code, state), do: {:stop, {:shutdown, {:closed, code}}, state}
end
