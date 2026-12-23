defmodule Helyx.Sessions do
  @moduledoc """
  The server-management API: the live and the saved sessions of a Core, and
  their start, resume, and stop (`docs/features/server-management.md`).

  The server configuration is the start options of `Helyx.Core`:
  `:sessions_dir` and the default `:model`. A Core runs at most 64
  sessions; a start or a resume over the cap gives
  `{:error, :too_many_sessions}`. A session that no client watches and that
  has no work stops for idleness and frees its place
  (`docs/features/idle-unload.md`). A resume of a session that runs in the
  Core attaches to it, also at the cap, and concurrent resumes of one id
  get one result; an attach with other `:provider_opts` than the running
  session's gives `{:error, :provider_opts_differ}`.

  `watch/2` follows every session of the Core without a subscription to
  each: the feed sends the `Live` of a session at its open and at each
  change of status or model, and the events of the types that the watcher
  names (`docs/features/session-feed.md`).
  """

  alias Helyx.Session
  alias Helyx.Session.{Id, Input}

  @call_timeout_ms 5_000

  @max_page 256
  @default_page 50

  defmodule Live do
    @moduledoc """
    One session of `Helyx.Sessions.list_live/1`, and the notice of a start,
    a resume, or a change of status or model that
    `Helyx.Sessions.watch/2` sends. `model` is the current model ref.
    `status` is `:idle` when the session has no turn and no wait after a
    turn, else `:running`. `parent` is the link of a child to the tool call
    that started it (`docs/features/agent-tool.md`), or nil.
    """
    @enforce_keys [:id, :instance_id, :cwd, :model, :status, :parent]
    defstruct @enforce_keys

    @type parent :: %{session_id: String.t(), call_id: String.t()} | nil

    @type t :: %__MODULE__{
            id: String.t(),
            instance_id: String.t(),
            cwd: String.t() | nil,
            model: String.t(),
            status: :idle | :running,
            parent: parent()
          }
  end

  defmodule Summary do
    @moduledoc """
    One saved session of `Helyx.Sessions.list_saved/2`. `mtime` is the POSIX
    time (in seconds) of the last update, 0 or more. `prompt` is the text of
    the first user message, or `""`.
    """
    @enforce_keys [:id, :cwd, :model, :mtime, :prompt]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            id: String.t(),
            cwd: String.t() | nil,
            model: String.t(),
            mtime: non_neg_integer(),
            prompt: String.t()
          }
  end

  defmodule Sync do
    @moduledoc """
    The full state of a session that `Helyx.Sessions.sync/1` asks for, sent
    from the session process to one watcher: the `Live` of the session and the
    ids of its open asks, at the send. Every notice of that session that the
    watcher gets after it is newer (`docs/features/session-feed.md`).
    """
    @enforce_keys [:live, :asks]
    defstruct @enforce_keys

    @type t :: %__MODULE__{live: Helyx.Sessions.Live.t(), asks: [String.t()]}
  end

  @doc """
  The sessions that run in `core`, at most 64, in no order. Each session
  answers a call; the calls run in parallel under one deadline of
  #{@call_timeout_ms} ms, and a session that does not answer in time, such
  as one in its open or its stop, is left out. A Core that is not running
  has none.
  """
  @spec list_live(Helyx.Core.name()) :: [Live.t()]
  def list_live(core) do
    # Registry also holds {:edit, id} keys; session keys are binaries.
    pids =
      Registry.select(Helyx.Core.sessions_registry(core), [
        {{:"$1", :"$2", :_}, [{:is_binary, :"$1"}], [:"$2"]}
      ])

    stream =
      Task.Supervisor.async_stream(Helyx.Core.task_supervisor(core), pids, &live/1,
        max_concurrency: max(length(pids), 1),
        timeout: :infinity
      )

    for {:ok, %Live{} = live} <- stream, do: live
  rescue
    # The Registry is gone with its Core, and so are the sessions.
    ArgumentError -> []
  end

  defp live(pid) do
    GenServer.call(pid, :live, @call_timeout_ms)
  catch
    :exit, _reason -> nil
  end

  @doc """
  Drops queued work and aborts any active or settling turn across live sessions
  of `core` that carries `grant`. Unrelated sessions and queued work stay intact.
  Returns `{:error, :timeout}` if any session did not confirm within #{@call_timeout_ms} ms.
  """
  @spec revoke_grant(Helyx.Core.name(), String.t()) :: :ok | {:error, :timeout}
  def revoke_grant(core, grant) when is_binary(grant) and byte_size(grant) > 0,
    do: revoke_grants(core, [grant])

  @doc """
  Revokes one or more grants in a single pass across live sessions of `core`.
  """
  @spec revoke_grants(Helyx.Core.name(), [String.t()]) :: :ok | {:error, :timeout}
  def revoke_grants(_core, []), do: :ok

  def revoke_grants(core, grants) when is_list(grants) do
    revoked = MapSet.new(grants)

    pids =
      Registry.select(Helyx.Core.sessions_registry(core), [
        {{:"$1", :"$2", :_}, [{:is_binary, :"$1"}], [:"$2"]}
      ])

    timed_out? =
      Helyx.Core.task_supervisor(core)
      |> Task.Supervisor.async_stream(
        pids,
        fn pid -> call_revoke(pid, revoked) end,
        max_concurrency: max(length(pids), 1),
        timeout: :infinity
      )
      |> Enum.any?(fn
        {:ok, :timeout} -> true
        _other -> false
      end)

    if timed_out?, do: {:error, :timeout}, else: :ok
  rescue
    ArgumentError -> :ok
  end

  defp call_revoke(pid, revoked) do
    GenServer.call(pid, {:revoke_grants, revoked}, @call_timeout_ms)
  catch
    :exit, {:timeout, _} -> :timeout
    :exit, _reason -> :ok
  end

  @doc """
  Sends one message to every session process of `core`, with no call and no
  wait: each session that is open answers the calling watcher with a
  `Helyx.Sessions.Sync` notice of its full state, through the same deliver
  rule as every notice of the feed. A session before its open sends nothing;
  a session that does not handle messages now answers when it does. The
  caller must be a watcher of the feed of `core`, or it gets
  `{:error, :not_watching}`. It returns at once
  (`docs/features/session-feed.md`).
  """
  @spec sync(Helyx.Core.name()) :: :ok | {:error, :not_watching}
  def sync(core) do
    if Registry.keys(Helyx.Core.feed_registry(core), self()) == [] do
      {:error, :not_watching}
    else
      pids =
        Registry.select(Helyx.Core.sessions_registry(core), [
          {{:"$1", :"$2", :_}, [{:is_binary, :"$1"}], [:"$2"]}
        ])

      for pid <- pids, do: send(pid, {:helyx_sync, self()})
      :ok
    end
  end

  @doc """
  Registers the calling process as a watcher of `core`: it gets the `Live`
  of every session of the Core at its open and at each change of status or
  model, and the events whose type is in `types`. A second `watch/2` by the
  same process replaces the first, and `unwatch/1` ends the notices.

  Messages, each from the session process:

    * `{:helyx_feed, session_pid, %Helyx.Sessions.Live{}}`
    * `{:helyx_feed, session_pid, %Helyx.Event{}}` for a named type
    * `{:helyx_feed, session_pid, %Helyx.Sessions.Sync{}}` after `sync/1`

  Per session the order is the send order: the first `Live` of an instance
  comes before every event of it, and a `Live` with a new status comes before
  the events of that status. A `Sync` is the full state at its send, so every
  notice of that session after it is newer. Notices of two sessions have no
  order. No notice tells of a stop: monitor `session_pid`, whose `:DOWN`
  reason `Helyx.Session.end_reason/1` maps.

  Returns the counter of the notices that the feed dropped, which
  `dropped/1` reads. A watcher whose mailbox is at
  `max_feed_queue/0` loses its notices, and the count says how many: read
  `list_live/1` again to repair the view. A `core` that is not running
  raises `ArgumentError`.
  """
  @spec watch(Helyx.Core.name(), [Helyx.Event.type()]) ::
          {:ok, :counters.counters_ref()} | {:error, :invalid_types}
  def watch(core, types) when is_list(types) do
    if Enum.all?(types, &(&1 in Helyx.Event.types())) do
      :ok = unwatch(core)
      dropped = :counters.new(1, [:write_concurrency])
      registry = Helyx.Core.feed_registry(core)

      for key <- Enum.uniq([:live | types]),
          do: {:ok, _} = Registry.register(registry, key, dropped)

      {:ok, dropped}
    else
      {:error, :invalid_types}
    end
  end

  def watch(_core, _types), do: {:error, :invalid_types}

  @doc "Ends the notices of the calling process to the feed of `core`."
  @spec unwatch(Helyx.Core.name()) :: :ok
  def unwatch(core) do
    registry = Helyx.Core.feed_registry(core)
    Enum.each(Registry.keys(registry, self()), &Registry.unregister(registry, &1))
  end

  @doc "The number of notices that the feed dropped for the watch of `ref`."
  @spec dropped(:counters.counters_ref()) :: non_neg_integer()
  def dropped(ref), do: :counters.get(ref, 1)

  @doc "The mailbox length of a watcher at which the feed drops its notices."
  @spec max_feed_queue() :: pos_integer()
  defdelegate max_feed_queue, to: Helyx.Session.Server.Feed, as: :max_queue

  @doc """
  One page of the saved sessions of `core`, newest first by update time, then
  by id. `:cwd` is a folder, or absent for every folder. `:limit` is from 1 to
  #{@max_page}, default #{@default_page}. `:after` is the `next` of the page
  before: the page holds the sessions after it in this order, so a session saved
  between two pages moves no item. `next` is nil on the last page.
  """
  @spec list_saved(Helyx.Core.name(), keyword()) ::
          {:ok, [Summary.t()], String.t() | nil}
          | {:error, :invalid_cwd | :invalid_limit | :invalid_cursor}
  def list_saved(core, opts) do
    with {:ok, scope} <- scope(opts),
         {:ok, limit} <- limit(Keyword.get(opts, :limit, @default_page)),
         {:ok, cursor} <- cursor(Keyword.fetch(opts, :after)) do
      case Helyx.Core.config(core, :sessions_dir) do
        nil -> {:ok, [], nil}
        _dir -> Helyx.Store.list_saved(Helyx.Core.store(core), scope, limit, cursor)
      end
    end
  end

  defp scope(opts) do
    case Keyword.fetch(opts, :cwd) do
      :error -> {:ok, :all}
      {:ok, cwd} -> Input.cwd(cwd)
    end
  end

  defp limit(limit) when is_integer(limit) and limit in 1..@max_page, do: {:ok, limit}
  defp limit(_limit), do: {:error, :invalid_limit}

  defp cursor(:error), do: {:ok, nil}

  defp cursor({:ok, cursor}) when is_binary(cursor) do
    with [mtime, id] <- String.split(cursor, ":", parts: 2),
         {mtime, ""} <- Integer.parse(mtime),
         true <- Id.valid?(id) do
      {:ok, {mtime, id}}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp cursor(_cursor), do: {:error, :invalid_cursor}

  @doc """
  The id of the session that `start/2` gives with `parent: %{session_id:
  session_id, call_id: call_id}`: derived from the link, so a client shows
  the child of a call before the call ends (`docs/features/agent-tool.md`).
  """
  @spec child_id(String.t(), String.t()) :: String.t()
  def child_id(session_id, call_id) when is_binary(session_id) and is_binary(call_id),
    do: Helyx.Session.Id.child(session_id, call_id)

  @doc """
  Starts a session as `Helyx.Session.start/2` does, with the `:sessions_dir`
  of `core`, and its default `:model` when `opts` names none. With neither
  model the error is `{:invalid_model_ref, ""}`.
  """
  @spec start(Helyx.Core.name(), keyword()) :: {:ok, Session.t()} | {:error, term()}
  def start(core, opts) do
    model = Keyword.get(opts, :model) || Helyx.Core.config(core, :model) || ""

    Session.start(
      core,
      Keyword.merge(opts, model: model, sessions_dir: Helyx.Core.config(core, :sessions_dir))
    )
  end

  @doc """
  Resumes a session as `Helyx.Session.resume/2` does, from the
  `:sessions_dir` of `core`: the session `:id`, in the folder that its
  stored row names when `opts` names no `:cwd`, or the newest session of
  `:cwd`. A Core with no `:sessions_dir` gives `{:error, :not_found}`. The
  result tells whether a process ran already (`:attached`) or this call
  started it (`:started`). The errors of the lookup are those of
  `Helyx.Store.pick/3`, and `:invalid_cwd` for a stored folder that a start
  would reject. They come after the tool checks.
  """
  @spec resume(Helyx.Core.name(), keyword()) ::
          {:ok, Session.t(), :started | :attached} | {:error, term()}
  def resume(core, opts) do
    case Helyx.Core.config(core, :sessions_dir) do
      nil -> {:error, :not_found}
      dir -> Session.resume(core, [sessions_dir: dir] ++ opts)
    end
  end

  @doc """
  Stops a session: a running turn aborts first, as at
  `Helyx.Session.abort/1`, then the session process stops, so each
  subscriber gets its end signal, whose `Helyx.Session.end_reason/1` is
  `:stopped`. Returns after the session ended: `:ok` when every handle of
  the session was released, and
  `{:error, {:not_released, handles}}` when a release failed or timed
  out, with the handles still held, or `:unknown` when the stop got no
  answer of the hands or another end of the session, such as a second stop
  or a Core stop, came first (`docs/features/session-lifecycle.md`,
  "Session stop"). A child process that left its process group can
  survive any stop. A session that is not running at the call gives
  `{:error, :session_not_found}`. The supervisor frees the place of the
  session in the cap when it handles the exit.

  With the pid of a session process, the stop acts on that process only,
  never on a later instance of its id, and a process that is gone gives
  `{:error, {:not_released, :unknown}}` (`docs/features/agent-tool.md`).
  """
  @spec stop(Session.t() | pid()) ::
          :ok | {:error, :session_not_found | {:not_released, [term()] | :unknown}}
  def stop(%Session{} = session) do
    case Session.pid(session) do
      nil -> {:error, :session_not_found}
      pid -> stop(pid)
    end
  end

  def stop(pid) when is_pid(pid) do
    ref = Process.monitor(pid)
    report = stop_pid(pid)

    # Wait for actual process exit; terminate/2 replies before exit completes.
    receive do
      {:DOWN, ^ref, :process, _pid, _reason} -> report
    end
  end

  defp stop_pid(pid) do
    :ok = GenServer.call(pid, :abort, :infinity)
    GenServer.call(pid, :stop, :infinity)
  catch
    :exit, {_reason, {GenServer, :call, _args}} -> {:error, {:not_released, :unknown}}
  end
end
