defmodule Helyx.Sessions do
  @moduledoc """
  Server-management API for a Core's live and saved sessions: listing, watching,
  starting, resuming, and stopping.

  Uses Core's `:sessions_dir` and default `:model`. A Core runs at most 64
  sessions (`{:error, :too_many_sessions}` past the cap). Unwatched idle
  sessions stop to free slots. Resuming a running session attaches to it even at
  the cap (coalescing concurrent resumes for one id); mismatched
  `:provider_opts` returns `{:error, :provider_opts_differ}`.

  `watch/2` observes all sessions in a Core without per-session subscriptions,
  delivering `Live` updates on open/status/model changes plus requested event
  types.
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
    that started it, the link of a forked session to its source session and cut
    message id, or nil.
    """
    @enforce_keys [:id, :instance_id, :cwd, :model, :status, :parent]
    defstruct @enforce_keys

    @type child_parent :: %{session_id: String.t(), call_id: String.t()}
    @type fork_parent :: %{kind: :fork, id: String.t(), at: String.t() | nil}
    @type parent :: child_parent() | fork_parent() | nil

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
    watcher gets after it is newer.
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
  Asynchronously requests a `Helyx.Sessions.Sync` snapshot from every open
  session of `core` to the calling watcher over the feed. Returns
  `{:error, :not_watching}` if the caller is not registered via `watch/2`.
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
  the child of a call before the call ends.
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
  Forks a persisted session of `core` into a new running session with copied
  history up to `:at` (a message id, or the latest committed entry when
  omitted). Provider harness `resume_ids` and provider-side compaction records
  are cleared so the fork starts a fresh harness session without reusing or
  mutating the source session.

  A Core with no `:sessions_dir` returns `{:error, :not_found}`. Supports
  `:at`, `:cwd`, `:model`, `:effort`, `:permission_mode` (default
  `:supervised`), `:interaction_mode` (default `:default`), `:tools` (narrows
  the source session's restriction), `:model_context`, `:provider_opts`, and
  `:max_output_tokens`.
  """
  @spec fork(Helyx.Core.name(), String.t(), keyword()) :: {:ok, Session.t()} | {:error, term()}
  def fork(core, source_id, opts \\ []) when is_list(opts) do
    case Helyx.Core.config(core, :sessions_dir) do
      nil -> {:error, :not_found}
      dir -> Session.fork(core, source_id, [sessions_dir: dir] ++ opts)
    end
  end

  @doc """
  Stops a session: aborts any running turn as in `Helyx.Session.abort/1`, then
  stops the session process so subscribers receive `:stopped`
  (`Helyx.Session.end_reason/1`). Returns after the process exits: `:ok` when
  all held handles are released, `{:error, {:not_released, handles}}` when a
  release fails or times out, or `{:error, {:not_released, :unknown}}` when the
  session exits concurrently before replying. Child processes that left their
  process group can outlive a stop. Returns `{:error, :session_not_found}` when
  the session handle is not running.

  Passing a session pid targets only that process instance, returning
  `{:error, {:not_released, :unknown}}` if it is already gone.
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

  @doc """
  Delivers an external tool result to a durably suspended tool call by `token`,
  reloading the session from `:sessions_dir` if it was unloaded by `IdleStop`
  or a restart.
  """
  @spec deliver_result(Helyx.Core.name(), String.t(), String.t(), term(), keyword()) ::
          :ok | {:error, term()}
  def deliver_result(core, session_id, token, result, opts \\ [])
      when is_binary(session_id) and is_binary(token) and is_list(opts) do
    with {:ok, normalized} <- Helyx.Session.Suspension.validate_delivery_result(result) do
      with_live_or_resumed(core, session_id, opts, &Session.deliver_result(&1, token, normalized))
    end
  end

  @doc """
  Answers a durable or live ask on `session_id`, reloading the session from
  `:sessions_dir` if it was unloaded while suspended.
  """
  @spec answer(Helyx.Core.name(), String.t(), String.t(), map(), keyword()) ::
          :ok | {:error, term()}
  def answer(core, session_id, ask_id, answer, opts \\ [])
      when is_binary(session_id) and is_binary(ask_id) and is_map(answer) and is_list(opts) do
    with :ok <- Session.check_answer(answer) do
      with_live_or_resumed(core, session_id, opts, &Session.answer(&1, ask_id, answer))
    end
  end

  defp with_live_or_resumed(core, session_id, [], fun) do
    case fun.(%Session{id: session_id, core: core}) do
      {:error, :session_not_found} ->
        with {:ok, session, _origin} <- resume(core, id: session_id) do
          fun.(session)
        end

      other ->
        other
    end
  end

  defp with_live_or_resumed(core, session_id, opts, fun) do
    with {:ok, session, _origin} <- resume(core, Keyword.merge(opts, id: session_id)) do
      fun.(session)
    end
  end

  defp stop_pid(pid) do
    :ok = GenServer.call(pid, :prepare_stop, :infinity)
    GenServer.call(pid, :stop, :infinity)
  catch
    :exit, {_reason, {GenServer, :call, _args}} -> {:error, {:not_released, :unknown}}
  end
end
