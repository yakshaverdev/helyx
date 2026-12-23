defmodule Helyx.Coordinator.DelegateWatcher do
  @moduledoc false
  # Watches one delegated session for `session_delegate` and wakes the parent
  # session with its outcome. One temporary Task under the Task.Supervisor of
  # Core per delegated session: it subscribes to the child before the child
  # gets its prompt, so it never misses the turn end. It ends at the first
  # turn end of the child, at the end of the child, or at its time limit, and
  # nothing restarts it.
  #
  # An open ask of the child sends a `waiting` notice, and the watch goes on
  # to the turn end. The parent gets each notice as a follow-up, which starts
  # a turn at once when no turn runs and queues after the running turn
  # otherwise. A parent that its idle stop unloaded loads through
  # `Helyx.Hub.resume/3` first (`Helyx.Send`).

  require Logger

  alias Helyx.{Event, Message, Session}

  @max_summary_bytes 8_000
  @max_ask_bytes 2_000
  @default_max_ms :timer.hours(6)
  @ready_ms 10_000

  @enforce_keys [:hub, :user, :core, :parent_id, :child_id, :title]

  defstruct [
    :hub,
    :user,
    :token,
    :limits,
    :core,
    :parent_id,
    :child_id,
    :title,
    :ref,
    :until,
    last: nil
  ]

  @type t :: %__MODULE__{}

  @doc """
  Starts the watcher of `watch.child_id` and returns when it has subscribed.
  The child must run. Gives `{:error, reason}` and leaves no process when the
  subscription fails.
  """
  @spec start(t()) :: {:ok, pid()} | {:error, term()}
  def start(%__MODULE__{core: core} = watch) do
    caller = self()
    tag = make_ref()

    case Task.Supervisor.start_child(Helyx.Core.task_supervisor(core), fn ->
           init(watch, caller, tag)
         end) do
      {:ok, pid} -> ready(pid, tag)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Stops a watcher that `start/1` gave, with no notice to the parent."
  @spec cancel(pid()) :: :ok
  def cancel(pid) do
    Process.exit(pid, :kill)
    :ok
  end

  defp ready(pid, tag) do
    monitor = Process.monitor(pid)

    receive do
      {^tag, :ok} ->
        Process.demonitor(monitor, [:flush])
        {:ok, pid}

      {^tag, {:error, reason}} ->
        Process.demonitor(monitor, [:flush])
        {:error, reason}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, reason}
    after
      @ready_ms ->
        Process.exit(pid, :kill)
        Process.demonitor(monitor, [:flush])
        {:error, :timeout}
    end
  end

  defp init(watch, caller, tag) do
    Process.set_label({__MODULE__, watch.child_id})

    case Session.subscribe(child(watch), tail: 1, attends: false) do
      {:ok, _snapshot, ref} ->
        send(caller, {tag, :ok})
        until = System.monotonic_time(:millisecond) + max_ms(watch.core)
        loop(%{watch | ref: ref, until: until})

      {:error, reason} ->
        send(caller, {tag, {:error, reason}})
    end
  end

  defp max_ms(core) do
    case Helyx.PluginConfig.get(core, :delegate_watch_ms, @default_max_ms) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> @default_max_ms
    end
  end

  # Re-check `until` on each event because a busy event stream can prevent `after` from firing.
  defp loop(%__MODULE__{ref: ref, child_id: id} = watch) do
    receive do
      {:helyx_event, %Event{session_id: ^id} = event} ->
        :ok = Session.ack(child(watch), event)
        if late?(watch), do: timed_out(watch), else: event(event, watch)

      {:DOWN, ^ref, :process, _pid, reason} ->
        down(Session.end_reason(reason), watch)

      {:helyx_end, ^ref, :slow} ->
        notify(
          watch,
          "failed",
          "the watch lost the events of the task; read it with session_read"
        )
    after
      max(watch.until - System.monotonic_time(:millisecond), 0) -> timed_out(watch)
    end
  end

  defp late?(watch), do: System.monotonic_time(:millisecond) >= watch.until

  defp event(%Event{type: :message_end, data: %{message: %Message{role: :assistant} = m}}, watch) do
    case Message.text(m) do
      "" -> loop(watch)
      text -> loop(%{watch | last: text})
    end
  end

  defp event(%Event{type: :turn_end, data: %{outcome: :done}}, watch),
    do: notify(watch, "completed", watch.last || "(the task gave no text)")

  defp event(%Event{type: :turn_end, data: %{outcome: :aborted}}, watch),
    do: notify(watch, "aborted", watch.last || "(the task was aborted before it gave text)")

  defp event(%Event{type: :turn_end, data: %{outcome: :error, error: error}}, watch),
    do: notify(watch, "failed", error)

  defp event(%Event{type: :ask, data: %{tool: tool, request: request}}, watch) do
    asked = cut(inspect(request, printable_limit: @max_ask_bytes), @max_ask_bytes)

    _ =
      deliver(watch, text(watch, "waiting", "the task waits on an open ask (#{tool}): #{asked}"))

    loop(watch)
  end

  defp event(_event, watch), do: loop(watch)

  defp down(:stopped, watch),
    do: notify(watch, "aborted", watch.last || "(the task session stopped before its turn ended)")

  defp down(:crashed, watch), do: notify(watch, "failed", "the task session crashed")

  defp timed_out(watch) do
    notify(
      watch,
      "waiting",
      "the task still runs after #{div(max_ms(watch.core), 1_000)} s and is no longer watched; " <>
        "follow it with session_wait or session_read"
    )
  end

  defp notify(watch, status, body), do: deliver(watch, text(watch, status, body))

  @doc false
  def text(watch, status, body) do
    title = if watch.title, do: " (#{watch.title})", else: ""
    "Delegated task #{watch.child_id}#{title} [#{status}]:\n" <> cut(body, @max_summary_bytes)
  end

  defp cut(text, max) do
    case Helyx.Text.cap(text, max, :head) do
      ^text -> text
      kept -> kept <> "\n[cut: #{byte_size(text)} bytes in all; read the session for the rest]"
    end
  end

  defp deliver(watch, text) do
    parent = %Session{id: watch.parent_id, core: watch.core}
    params = %{"session" => watch.parent_id, "text" => text}

    opts =
      [origin: %{kind: :product, id: "delegate:" <> watch.child_id}] ++
        if(watch.token, do: [grant: watch.token], else: []) ++
        if(watch.limits, do: [limits: watch.limits], else: [])

    with :ok <-
           Helyx.Hub.authorize(watch.hub, watch.user, "follow_up", params, token: watch.token),
         :ok <-
           Helyx.Send.text(
             parent,
             &follow_up(&1, text, opts),
             fn ->
               Helyx.Hub.resume(watch.hub, watch.user, watch.parent_id, token: watch.token)
             end
           ) do
      :ok
    else
      {:error, reason} ->
        Logger.warning(
          "session_delegate: the outcome of #{watch.child_id} did not reach " <>
            "#{watch.parent_id}: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp follow_up(session, text, origin) do
    Session.send_text(session, :follow_up, text, origin)
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp child(watch), do: %Session{id: watch.child_id, core: watch.core}
end
