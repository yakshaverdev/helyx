defmodule Helyx.Session do
  @moduledoc """
  One conversation with one agent: a supervised process under Core that owns the
  transcript and the current turn. Clients subscribe to its events and send
  prompts.

      {:ok, session} = Helyx.Session.start(core, model: "fake/echo")
      {:ok, snapshot, ref} = Helyx.Session.subscribe(session)
      :ok = Helyx.Session.prompt(session, "hello")
      # then {:helyx_event, %Helyx.Event{}}, and a :DOWN at the end

  The turn and the late calls are in `docs/features/session-lifecycle.md`;
  every message has an id and every user message an origin
  (`docs/features/message-identity.md`). A session that no client watches and
  that has no work stops for idleness after the Core option `:idle_stop_ms`,
  and `Helyx.Store` resumes it (`docs/features/idle-unload.md`).
  """

  alias Helyx.ModelRef
  alias Helyx.Session.{Call, History, Id, Input, Limits, Server, Snapshot}
  alias Helyx.Session.Server.State

  @enforce_keys [:id, :core]
  defstruct [:id, :core]

  @call_timeout_ms 5_000

  @type t :: %__MODULE__{id: String.t(), core: Helyx.Core.name()}

  @typedoc "An error of `prompt/3`, `steer/3`, and `follow_up/3`."
  @type send_error ::
          :text_too_large
          | :invalid_utf8
          | :invalid_origin
          | :invalid_actor
          | :invalid_limits
          | :invalid_grant
          | :limits_exceeded
          | :queue_full
          | :session_not_found

  @doc "The most bytes of a text to `prompt/3`, `steer/3`, `follow_up/3`, and `compact/2`: 4 MiB."
  @spec max_text_bytes() :: pos_integer()
  defdelegate max_text_bytes, to: Input

  @typedoc """
  How a harness provider asks before it acts (`docs/features/harness-modes.md`):
  `:supervised` asks before each tool that changes anything, `:auto_accept_edits`
  takes file edits without asking, `:auto` lets the harness decide, and
  `:full_access` asks nothing (the default).
  """
  @type permission_mode :: :supervised | :auto_accept_edits | :auto | :full_access

  @typedoc "`:plan` makes a harness plan, read-only, before it acts; `:default` does not."
  @type interaction_mode :: :default | :plan

  @typedoc "An error that stops a model ref from resolving to a provider plugin."
  @type model_error ::
          {:invalid_model_ref, String.t()}
          | {:unknown_provider, String.t()}
          | {:provider_not_allowed, String.t()}
          | {:max_output_tokens_unsupported, String.t()}
          | {:tools_limit_unsupported, String.t()}

  @doc """
  Starts a session under Core. `:model` is required, and the ref resolves as in
  `set_model/2`. `:cwd` is an optional working directory path (default `nil`). `:tools` names the
  tools, all if nil (a non-nil list also disables dynamic tool sources and
  refuses providers with native tools); `:providers` restricts allowed provider
  ids (model ref prefixes), all if nil; `:parent` links a child to a tool call
  (docs/features/agent-tool.md); `:model_context` names a ModelContext plugin,
  the first if nil; `:provider_opts` goes to each `init/3`; `:max_output_tokens`
  limits each assistant message. `:permission_mode` and `:interaction_mode`
  (`t:permission_mode/0`, `t:interaction_mode/0`) go to each `init/3` too, and
  `set_mode/2` changes them for later turns. `:effort`, as at `set_model/3`,
  goes to each `init/3` too. With `:sessions_dir` the session and its
  non-secret execution limits (`:tools`, `:permission_mode`,
  `:interaction_mode`, `:max_output_tokens`, `:providers`) are persisted to
  `Helyx.Store` (docs/features/server-management.md).

  `:sessions_dir` is absent (in-memory only) or the folder of the Core. Errors:
  `{:error, :invalid_cwd}`, `{:error, :invalid_parent}`,
  `{:error, :invalid_tools}`, `{:error, :invalid_providers}`,
  `{:error, :invalid_model_context}`, `{:error, :invalid_provider_opts}`,
  `{:error, :invalid_max_output_tokens}`, `{:error, :invalid_mode}`, the model
  errors of `t:model_error/0`, `{:error, {:invalid_option, :sessions_dir}}`,
  `{:error, :editing}`, `{:error, :open_timeout}`,
  `{:error, {:create_failed, reason}}`, and `{:error, :too_many_sessions}`.
  """
  @spec start(Helyx.Core.name(), keyword()) :: {:ok, t()} | {:error, model_error() | term()}
  def start(core \\ Helyx.Core, opts) do
    # Resolve plugins before creating the store row to minimize orphan rows on failed starts.
    with {:ok, dir} <- Input.sessions_dir(core, opts),
         {:ok, cwd} <- Input.cwd_option(opts),
         {:ok, provider_opts} <- Input.provider_opts(opts),
         {:ok, modes} <- Input.modes(opts),
         {:ok, parent, only, model_context, limit, providers} <- Input.start_options(core, opts),
         {:ok, exclude} <- Input.exclude_tools(opts),
         {:ok, id} <- start_id(opts, parent),
         limits =
           Limits.from_start(
             only,
             modes.permission_mode,
             modes.interaction_mode,
             limit,
             providers
           ),
         {:ok, tools, sources} <-
           Input.tools(core, limits.tools, exclude: exclude, no_sources?: parent != nil),
         concurrent = Helyx.Tool.concurrent(tools),
         {:ok, {ref, provider}} <- Input.model(core, Keyword.fetch!(opts, :model), limits) do
      state = %State{
        id: id,
        core: core,
        model: ref,
        provider: provider,
        cwd: cwd,
        parent: parent,
        deadline_ms: State.deadline_ms(core)
      }

      init =
        Map.merge(modes, %{provider_opts: provider_opts, max_output_tokens: limit, limits: limits})

      Server.create(
        %{state | init: init, plugins: %{state.plugins | model_context: model_context}},
        {tools, concurrent, sources, limits.tools, exclude},
        Server.Open.create_spec(core, dir, id, cwd, ModelRef.to_string(ref), parent, limits)
      )
    end
  end

  defp start_id(opts, nil) do
    case Keyword.get(opts, :id) do
      nil -> {:ok, Id.new()}
      id when is_binary(id) -> if Id.valid?(id), do: {:ok, id}, else: {:error, :invalid_id}
      _other -> {:error, :invalid_id}
    end
  end

  defp start_id(opts, parent) do
    case Keyword.get(opts, :id) do
      nil -> {:ok, Id.child(parent.session_id, parent.call_id)}
      _explicit -> {:error, :invalid_id}
    end
  end

  @doc """
  Resumes from `:sessions_dir` the session `Helyx.Store.pick/3` picks:
  with `:id`, that session (matching `:cwd` only if explicitly passed);
  with `:cwd`, the newest top-level session for that working directory;
  with neither, the newest top-level session that has no working directory
  (`cwd: nil`). `:cwd`,
  the tool checks, the model ref, `:provider_opts`, the modes, `:tools`,
  `:providers`, and `:max_output_tokens` are as in `start/2`. When starting a
  stopped session, persisted limits and requested limits combine monotonically
  so a restart or omitted option never broadens a restricted session. When
  attaching to a running session, `:require_limits` (`true`) or explicit
  `:tools`, `:max_output_tokens`, or `:providers` checks that the live session
  satisfies those limits and returns `{:error, :limits_exceeded}` otherwise,
  without changing the live session's modes; interactive mode attaches without
  `:require_limits` keep the running session's modes. `:sessions_dir` is the
  folder of the Core. The result tells whether a process ran already
  (`:attached`) or this call started it (`:started`); other `:provider_opts`
  to a running session give `{:error, :provider_opts_differ}`
  (docs/features/server-management.md).
  """
  @spec resume(Helyx.Core.name(), keyword()) ::
          {:ok, t(), :started | :attached} | {:error, model_error() | term()}
  def resume(core \\ Helyx.Core, opts) do
    _ = Keyword.fetch!(opts, :sessions_dir)
    header? = Keyword.has_key?(opts, :id) and not Keyword.has_key?(opts, :cwd)
    effort = Keyword.get(opts, :effort)
    persist_limits? = Keyword.get(opts, :persist_limits, true)

    with {:ok, dir} <- Input.sessions_dir(core, opts),
         {:ok, cwd} <- if(header?, do: {:ok, :any}, else: Input.cwd_option(opts)),
         {:ok, provider_opts} <- Input.provider_opts(opts),
         true <- Input.effort?(effort) || {:error, :invalid_mode},
         true <- is_boolean(persist_limits?) || {:error, :invalid_limits},
         {:ok, requested_limits, require_limits?} <- Limits.from_resume(opts),
         store = if(dir, do: Helyx.Core.store(core)),
         {:ok, id, cwd, effective_only} <-
           pick_with_limits(store, core, cwd, Keyword.take(opts, [:id]), requested_limits),
         {:ok, tools, sources} <- Input.tools(core, effective_only) do
      concurrent = Helyx.Tool.concurrent(tools)

      state = %State{
        id: id,
        core: core,
        model: nil,
        provider: nil,
        cwd: cwd,
        deadline_ms: State.deadline_ms(core)
      }

      state = %{
        state
        | init: %{
            state.init
            | provider_opts: provider_opts,
              effort: effort,
              limits: requested_limits
          }
      }

      attach_limits = Limits.attach_required(requested_limits, require_limits?)

      Server.start(
        state,
        {tools, concurrent, sources, effective_only},
        &Server.Open.load(
          &1,
          store,
          {tools, concurrent, sources},
          requested_limits,
          persist_limits?
        ),
        attach_limits
      )
    end
  end

  defp pick_with_limits(store, core, cwd, pick_opts, requested_limits) do
    case pick_session(store, cwd, pick_opts) do
      {:ok, id, found_cwd} ->
        saved_only = saved_tools_limit(store, id)
        {:ok, id, found_cwd, Limits.narrow_tools(saved_only, requested_limits.tools)}

      {:error, _reason} = error ->
        with {:ok, tools, _sources} <- Input.tools(core, requested_limits.tools) do
          _ = Helyx.Tool.concurrent(tools)
          error
        end
    end
  end

  defp saved_tools_limit(store, id) do
    case Helyx.Store.find(store, id) do
      {:ok, %{limits: %Limits{tools: tools}}} -> tools
      _other -> nil
    end
  end

  defp pick_session(nil, _cwd, _opts), do: {:error, :not_found}
  defp pick_session(store, cwd, opts), do: Helyx.Store.pick(store, cwd, opts)

  @doc """
  Subscribes the caller to the session's events, delivered as
  `{:helyx_event, event}`, and returns `{:ok, snapshot, ref}`, where `ref` is
  the caller's monitor of the session process. With `answers: true` the caller
  can answer asks (`answer/3`). With `attends: false` (default `true`) the
  subscription does not count as an attending client for the turn inactivity
  deadline. One end signal, `{:DOWN, ref, :process, pid,
  reason}`, follows the last event. With `tail: n` the snapshot holds the newest
  messages only, and with `after: {instance_id, seq}` the result is
  `{:ok, {:replay, events}, ref}` when the ring serves the interval, else the
  snapshot. Errors: `{:error, :session_not_found}`, `{:error, :invalid_after}`,
  and `{:error, :invalid_limit}` (docs/features/replay-ring.md).
  """
  @spec subscribe(t(), keyword()) ::
          {:ok, Snapshot.t() | {:replay, [Helyx.Event.t()]}, reference()}
          | {:error, :session_not_found | :invalid_limit | :invalid_after}
  def subscribe(%__MODULE__{} = session, opts \\ []) do
    case {History.subscribe(opts), pid(session)} do
      {{:error, _} = error, _pid} -> error
      {_opts, nil} -> {:error, :session_not_found}
      {{:ok, opts}, pid} -> Call.subscribe(pid, opts, @call_timeout_ms)
    end
  end

  @doc """
  Acks every event of the caller's subscription up to `seq`; with an event in
  place of `seq` it acks only each 1,024th `seq`. Past 16,384 unacked events the
  session ends the subscription with `{:helyx_end, ref, :slow}`
  (docs/features/replay-ring.md).
  """
  @spec ack(t(), non_neg_integer() | Helyx.Event.t()) :: :ok
  def ack(session, %Helyx.Event{seq: seq}),
    do: if(rem(seq, 1_024) == 0, do: ack(session, seq), else: :ok)

  def ack(%__MODULE__{} = session, seq) when is_integer(seq) and seq >= 0 do
    with pid when is_pid(pid) <- pid(session), do: send(pid, {:ack, self(), seq})
    :ok
  end

  @doc """
  A page of the live transcript before the message with id `before`, oldest
  first, `limit: n` (1 to 1,000, default 200). `next` is the id to pass for the
  page before it, nil when `older` is 0 (docs/features/session-snapshot.md).
  """
  @spec history(t(), String.t(), String.t(), keyword()) ::
          {:ok, History.history_page()}
          | {:error, :session_not_found | :instance_changed | :unknown_message | :invalid_limit}
  def history(%__MODULE__{} = session, instance_id, before, opts \\ [])
      when is_binary(instance_id) and is_binary(before) do
    with {:ok, limit} <- History.limit(opts),
         do: call(session, {:history, instance_id, before, limit})
  end

  @max_answer_bytes 16_384

  @doc "The most bytes of the JSON of an answer (`answer/3`)."
  @spec max_answer_bytes() :: pos_integer()
  def max_answer_bytes, do: @max_answer_bytes

  @doc """
  Gives an answer that passes `check_answer/1` to the open ask `ask_id`; the
  session emits `:ask_end`. Any other id, as of an answered ask or one whose
  call or turn ended, gets `{:error, :not_waiting}`
  (docs/features/question-tool.md). An optional `actor: %{id: id, name: name}`
  names the person who answered; the `:ask_end` event carries it.
  """
  @spec answer(t(), String.t(), map(), keyword()) ::
          :ok | {:error, :invalid_answer | :invalid_actor | :not_waiting | :session_not_found}
  def answer(%__MODULE__{} = session, ask_id, answer, opts \\ [])
      when is_binary(ask_id) and is_list(opts) do
    with :ok <- check_answer(answer),
         {:ok, actor} <- Input.actor(opts),
         do: call(session, {:answer, ask_id, answer, actor})
  end

  @doc """
  Checks an answer with no session: a JSON object of valid UTF-8 whose JSON is
  at most #{@max_answer_bytes} bytes. The check stops past the bound, so a
  transport runs it before a worker holds the answer.
  """
  @spec check_answer(term()) :: :ok | {:error, :invalid_answer}
  def check_answer(answer) do
    case Input.json_object(answer, @max_answer_bytes, 64) do
      :ok -> :ok
      :error -> {:error, :invalid_answer}
    end
  end

  @doc """
  The reason of an end signal as a client gets it: `:stopped` for an exit with
  `:normal`, `:shutdown`, or `{:shutdown, term}`, and `:crashed` for any other.
  """
  @spec end_reason(term()) :: :stopped | :crashed
  def end_reason(reason) when reason in [:normal, :shutdown], do: :stopped
  def end_reason({:shutdown, _}), do: :stopped
  def end_reason(_reason), do: :crashed

  @doc """
  The result of a tool call that the session ended without a result, such as at
  an abort. Clients match this value.
  """
  @spec aborted_result() :: {:error, String.t()}
  def aborted_result, do: {:error, "aborted"}

  @doc "The pid behind a session handle, or nil when the session is not running."
  @spec pid(t()) :: pid() | nil
  def pid(%__MODULE__{id: id, core: core}) do
    GenServer.whereis(Server.via(core, id))
  rescue
    # The Registry is gone with its Core, and so is the session.
    ArgumentError -> nil
  end

  @doc """
  Sends a prompt. Starts a turn if none is running. Errors:
  `{:error, :text_too_large}`, `{:error, :invalid_utf8}`, and
  `{:error, :queue_full}`. Its message has the origin `:user`; product code
  passes `origin: %{kind: :product, id: id}`, else `{:error, :invalid_origin}`.
  An optional `actor: %{id: id, name: name}` names the person who sent it
  (`Helyx.Message.actor?/1`), else `{:error, :invalid_actor}`.
  `steer/3` and `follow_up/3` take both too (docs/features/message-identity.md).
  The ModelContext plugin of the session can replace a text of the user
  origin (`Helyx.ModelContext.user_text/2`).
  """
  @spec prompt(t(), String.t(), keyword()) :: :ok | {:error, :turn_running | send_error()}
  def prompt(%__MODULE__{} = session, text, opts \\ []) when is_binary(text) and is_list(opts),
    do: send_user(session, :prompt, text, opts)

  @doc """
  Steers the running turn; with no turn running it starts a turn, like a
  prompt. `:ok` means that the session accepted the steer, which counts with
  the open sent steers to 32 (`{:error, :queue_full}`). The text takes the
  checks of `prompt/3`. An abort or a failure gives a queued steer back in a
  `:queue_dropped` event, and an unconfirmed one gets a `:steer_unconfirmed`
  event (docs/features/session-lifecycle.md).
  """
  @spec steer(t(), String.t(), keyword()) :: :ok | {:error, send_error()}
  def steer(%__MODULE__{} = session, text, opts \\ []) when is_binary(text) and is_list(opts),
    do: send_user(session, :steer, text, opts)

  @doc """
  Queues a follow-up prompt, which opens its own turn after the current one ends
  normally. With no turn running it starts a turn at once. The text takes the
  checks of `prompt/3`, and a full queue gives `{:error, :queue_full}`
  (docs/features/session-lifecycle.md).
  """
  @spec follow_up(t(), String.t(), keyword()) :: :ok | {:error, send_error()}
  def follow_up(%__MODULE__{} = session, text, opts \\ []) when is_binary(text) and is_list(opts),
    do: send_user(session, :follow_up, text, opts)

  @doc """
  Compacts the context as a turn with no user message, by the provider or the
  Compaction plugin. A running turn aborts first, and a second compaction before
  the end gives `{:error, :turn_running}`
  (docs/features/summary-compaction.md).
  """
  @spec compact(t(), String.t()) ::
          :ok | {:error, :turn_running | :text_too_large | :invalid_utf8 | :session_not_found}
  def compact(%__MODULE__{} = session, instructions \\ "") when is_binary(instructions),
    do: send_text(session, {:compact, instructions}, instructions)

  defp send_user(session, op, text, opts),
    do:
      with(
        {:ok, origin} <- Input.origin(opts),
        {:ok, actor} <- Input.actor(opts),
        {:ok, limits} <- Input.limits(opts),
        {:ok, grants} <- Input.grant(opts),
        :ok <- Input.text(text),
        {:ok, text} <- user_text(session, origin, text, &Call.call/3),
        do: send_text(session, {op, text, origin, actor, limits, grants}, text)
      )

  defp user_text(_session, %{kind: :product}, text, _call), do: {:ok, text}

  defp user_text(session, %{kind: :user}, text, call) do
    with {:ok, module, cwd} <- call.(session, :user_text_context, @call_timeout_ms) do
      if module != nil and Code.ensure_loaded?(module) and
           function_exported?(module, :user_text, 2) do
        {:ok, module.user_text(text, core: session.core, session_id: session.id, cwd: cwd)}
      else
        {:ok, text}
      end
    end
  end

  defp send_text(session, request, text),
    do: with(:ok <- Input.text(text), do: call(session, request))

  @doc false
  # Like prompt/steer/follow_up, but returns {:error, {:stopped, reason}} so Helyx.Send can retry.
  @spec send_text(t(), :prompt | :steer | :follow_up, String.t(), keyword()) ::
          :ok | {:error, {:stopped, term()}} | {:error, send_error()}
  def send_text(%__MODULE__{} = session, op, text, opts)
      when op in [:prompt, :steer, :follow_up] and is_binary(text) and is_list(opts) do
    with {:ok, origin} <- Input.origin(opts),
         {:ok, actor} <- Input.actor(opts),
         {:ok, limits} <- Input.limits(opts),
         {:ok, grants} <- Input.grant(opts),
         :ok <- Input.text(text),
         {:ok, text} <- user_text(session, origin, text, &Call.send/3),
         :ok <- Input.text(text) do
      Call.send(session, {op, text, origin, actor, limits, grants}, @call_timeout_ms)
    end
  end

  @doc """
  Switches the session's model. The ref is parsed and its provider resolved like
  the `:model` of `start/2`, and each error is a `t:model_error/0`: the model
  stays as it was. The switch goes out as a `:model_change` event and is
  persisted in `Helyx.Store`. A running turn keeps the model it started with.

  `:effort` in `opts` is the reasoning effort of the new model, 1 to 32 bytes
  such as `"high"`, or nil (the default) for the default of the provider. It
  goes to each `init/3` as `:effort`, as at `start/2`, and is not persisted.
  A bad effort gives `{:error, :invalid_mode}`.
  """
  @spec set_model(t(), String.t(), keyword()) ::
          :ok | {:error, model_error() | :invalid_mode | :session_not_found}
  def set_model(%__MODULE__{core: core} = session, string, opts \\ []) when is_binary(string) do
    effort = Keyword.get(opts, :effort)

    with true <- Input.effort?(effort) || {:error, :invalid_mode},
         {:ok, {ref, info}} <- Input.resolve_model(core, string) do
      call(
        session,
        {:set_model, ref, info.module, info.max_output_tokens?, info.native_tools?, effort}
      )
    end
  rescue
    # The plugin table is gone with its Core, and so is the session.
    ArgumentError -> {:error, :session_not_found}
  end

  @doc """
  Sets the `:permission_mode` and the `:interaction_mode` of the session; an
  absent key keeps its mode. Increases apply only to later turns; decreases
  apply immediately to subsequent Helyx tool calls and approvals in a running
  turn (a running native harness keeps its launch modes until idle — call
  `abort/1` to stop it immediately). When idle, a provider whose launch modes
  differ closes so the next turn starts anew (`docs/features/harness-modes.md`).
  Errors: `{:error, :invalid_mode}` and `{:error, :session_not_found}`.
  """
  @spec set_mode(t(), keyword()) :: :ok | {:error, :invalid_mode | :session_not_found}
  def set_mode(%__MODULE__{} = session, opts) when is_list(opts) do
    with {:ok, modes} <- mode_changes(opts), do: call(session, {:set_mode, modes})
  end

  defp mode_changes(opts) do
    keys = [:permission_mode, :interaction_mode]
    base = %{permission_mode: :full_access, interaction_mode: :default}

    with true <- Keyword.keyword?(opts) and Enum.all?(Keyword.keys(opts), &(&1 in keys)),
         {:ok, _modes} <- Input.modes(opts, base) do
      {:ok, Map.new(opts)}
    else
      _invalid -> {:error, :invalid_mode}
    end
  end

  @doc """
  Aborts the turn, or the wait after it. A running turn ends at once as
  `:aborted`, each open tool call gets an `aborted` error result, and queued
  texts go back in a `:queue_dropped` event before `turn_end`; the call waits
  until the end of the wait. An unconfirmed resource release returns `:ok` and
  gives a `:notice` (docs/features/session-lifecycle.md).
  """
  @spec abort(t()) :: :ok | {:error, :session_not_found}
  def abort(%__MODULE__{} = session), do: call(session, :abort, :infinity)

  defp call(session, request, timeout \\ @call_timeout_ms),
    do: Call.call(session, request, timeout)
end
