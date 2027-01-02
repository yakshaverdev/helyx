defmodule Helyx.Session do
  @moduledoc """
  One conversation with one agent: a supervised process under Core that owns the
  transcript and the current turn. Clients subscribe to its events and send
  prompts.

      {:ok, session} = Helyx.Session.start(core, model: "fake/echo")
      {:ok, snapshot, ref} = Helyx.Session.subscribe(session)
      :ok = Helyx.Session.prompt(session, "hello")
      # then {:helyx_event, %Helyx.Event{}}, and a :DOWN at the end

  Every message carries an `id` and every user message carries an `origin`. An
  unwatched, idle session stops after Core's `:idle_stop_ms` and can be resumed
  from `Helyx.Store`.
  """

  require Logger

  alias Helyx.{Message, ModelRef}
  alias Helyx.Session.{Call, History, Id, Input, Server, Snapshot}
  alias Helyx.Session.Server.State

  @enforce_keys [:id, :core]
  defstruct [:id, :core]

  @call_timeout_ms 5_000

  @type t :: %__MODULE__{id: String.t(), core: Helyx.Core.name()}

  @typedoc "An error of `prompt/3`, `steer/3`, and `follow_up/3`."
  @type send_error ::
          :text_too_large
          | :invalid_utf8
          | :invalid_content
          | :invalid_origin
          | :invalid_mode
          | :mode_exceeded
          | :queue_full
          | :turn_suspended
          | :session_not_found
          | :product_context_failed

  @doc "The most bytes of a text to `prompt/3`, `steer/3`, `follow_up/3`, and `compact/2`: 4 MiB."
  @spec max_text_bytes() :: pos_integer()
  defdelegate max_text_bytes, to: Input

  @typedoc """
  How a harness provider asks before it acts:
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
          | {:max_output_tokens_unsupported, String.t()}
          | {:tools_limit_unsupported, String.t()}

  @doc """
  Starts a session under Core. `:model` is required and resolves as in
  `set_model/2`. `:cwd` is an optional working directory path (default `nil`).
  `:tools` restricts the tool set (a non-nil list disables dynamic tool sources
  and refuses native-tool providers); `:parent` links a child session to a tool
  call; `:model_context` selects a ModelContext plugin (defaulting to the
  first); `:provider_opts`, `:max_output_tokens`, `:permission_mode`,
  `:interaction_mode`, and `:effort` are forwarded to each provider `init/3`.
  With `:sessions_dir`, the session and any `:tools` restriction are persisted
  to `Helyx.Store`.

  `:sessions_dir` is absent (in-memory) or Core's sessions folder. Errors:
  `{:error, :invalid_cwd}`, `{:error, :invalid_parent}`,
  `{:error, :invalid_tools}`, `{:error, :invalid_model_context}`,
  `{:error, :invalid_provider_opts}`, `{:error, :invalid_max_output_tokens}`,
  `{:error, :invalid_mode}`, `t:model_error/0`,
  `{:error, {:invalid_option, :sessions_dir}}`, `{:error, :open_timeout}`,
  `{:error, {:create_failed, reason}}`, and `{:error, :too_many_sessions}`.
  """
  @spec start(Helyx.Core.name(), keyword()) :: {:ok, t()} | {:error, model_error() | term()}
  def start(core \\ Helyx.Core, opts) do
    # Resolve plugins before creating the store row to minimize orphan rows on failed starts.
    with {:ok, dir} <- Input.sessions_dir(core, opts),
         {:ok, cwd} <- Input.cwd_option(opts),
         {:ok, provider_opts} <- Input.provider_opts(opts),
         {:ok, modes} <- Input.modes(opts),
         {:ok, parent, only, model_context, limit} <- Input.start_options(core, opts),
         {:ok, exclude} <- Input.exclude_tools(opts),
         {:ok, id} <- start_id(parent),
         plugin_generation = Helyx.Core.PluginState.snapshot!(core).generation,
         {:ok, tools, sources} <-
           Input.tools(core, only, exclude: exclude, no_sources?: parent != nil),
         concurrent = Helyx.Tool.concurrent(tools),
         {:ok, {ref, provider}} <-
           Input.model(core, Keyword.fetch!(opts, :model),
             max_output_tokens: limit,
             tools_restricted?: only != nil
           ) do
      state = %State{
        id: id,
        core: core,
        model: ref,
        provider: provider,
        cwd: cwd,
        parent: parent,
        plugin_generation: plugin_generation,
        deadline_ms: State.deadline_ms(core)
      }

      init = Map.merge(modes, %{provider_opts: provider_opts, max_output_tokens: limit})

      Server.create(
        %{
          state
          | init: init,
            plugins: %{
              state.plugins
              | model_context: model_context,
                explicit_model_context: model_context
            }
        },
        {tools, concurrent, sources, only, exclude},
        Server.Open.create_spec(core, dir, id, cwd, ModelRef.to_string(ref), parent, only)
      )
    end
  end

  defp start_id(nil), do: {:ok, Id.new()}

  defp start_id(parent), do: {:ok, Id.child(parent.session_id, parent.call_id)}

  @doc """
  Resumes from `:sessions_dir` the session `Helyx.Store.pick/3` picks:
  with `:id`, that session (matching `:cwd` only if explicitly passed);
  with `:cwd`, the newest top-level session for that working directory;
  with neither, the newest top-level session that has no working directory
  (`cwd: nil`). `:cwd`, the tool checks, the model ref, `:provider_opts`,
  `:tools`, and `:max_output_tokens` are as in `start/2`. `:permission_mode`
  defaults to `:supervised` and `:interaction_mode` defaults to `:default`
  when starting a stopped session; attaching to a running session keeps its
  current modes and `:max_output_tokens`. Any persisted `:tools` restriction is
  preserved on resume; passing `:tools` narrows the started process without
  overwriting the stored list, and on attach rejects native-tool providers
  (`{:error, {:tools_limit_unsupported, id}}`) or broader live tool sets
  (`{:error, :tools_exceeded}`). `:sessions_dir` is the folder of the Core.
  The result tells whether a process ran already (`:attached`) or this call
  started it (`:started`); other `:provider_opts` to a running session give
  `{:error, :provider_opts_differ}`.
  """
  @spec resume(Helyx.Core.name(), keyword()) ::
          {:ok, t(), :started | :attached} | {:error, model_error() | term()}
  def resume(core \\ Helyx.Core, opts) do
    _ = Keyword.fetch!(opts, :sessions_dir)
    header? = Keyword.has_key?(opts, :id) and not Keyword.has_key?(opts, :cwd)

    with {:ok, dir} <- Input.sessions_dir(core, opts),
         {:ok, cwd} <- if(header?, do: {:ok, :any}, else: Input.cwd_option(opts)),
         {:ok, provider_opts} <- Input.provider_opts(opts),
         {:ok, modes} <-
           Input.modes(opts, %{permission_mode: :supervised, interaction_mode: :default}),
         {:ok, requested_tools} <- Input.tools_option(opts[:tools]),
         {:ok, limit} <- Input.max_output_tokens_option(opts[:max_output_tokens]),
         store = if(dir, do: Helyx.Core.store(core)),
         {:ok, id, cwd, effective_only} <-
           pick_with_tools(store, core, cwd, Keyword.take(opts, [:id]), requested_tools),
         plugin_generation = Helyx.Core.PluginState.snapshot!(core).generation,
         {:ok, tools, sources} <- Input.tools(core, effective_only) do
      concurrent = Helyx.Tool.concurrent(tools)

      state = %State{
        id: id,
        core: core,
        model: nil,
        provider: nil,
        cwd: cwd,
        plugin_generation: plugin_generation,
        deadline_ms: State.deadline_ms(core)
      }

      init = Map.merge(modes, %{provider_opts: provider_opts, max_output_tokens: limit})
      state = %{state | init: init}

      Server.start(
        state,
        {tools, concurrent, sources, effective_only, []},
        &Server.Open.load(&1, store, {tools, concurrent, sources}, requested_tools),
        requested_tools
      )
    end
  end

  @doc """
  Forks persisted session `source_id` from `:sessions_dir` into a new running
  session with a fresh id and copied prefix entries up to `:at` (a message id,
  or latest when omitted). Provider harness `resume_ids` and provider-side
  compaction records are stripped on fork.

  `:cwd` inherits the source session's working directory unless passed
  explicitly (including `cwd: nil`). `:model` inherits the source session's
  model at the fork point unless overridden. `:permission_mode` defaults to
  `:supervised` and `:interaction_mode` defaults to `:default`. `:tools`
  narrows any persisted `:tools` restriction on the source session without
  widening it.
  """
  @spec fork(Helyx.Core.name(), String.t(), keyword()) ::
          {:ok, t()} | {:error, model_error() | term()}
  def fork(core \\ Helyx.Core, source_id, opts) when is_list(opts) do
    _ = Keyword.fetch!(opts, :sessions_dir)

    with {:ok, dir} <- Input.sessions_dir(core, opts),
         {:ok, cwd_opt} <- Input.fork_cwd_option(opts),
         {:ok, provider_opts} <- Input.provider_opts(opts),
         {:ok, modes} <-
           Input.modes(opts, %{permission_mode: :supervised, interaction_mode: :default}),
         {:ok, requested_tools} <- Input.tools_option(opts[:tools]),
         {:ok, model_context} <- Input.model_context(core, opts[:model_context]),
         {:ok, limit} <- Input.max_output_tokens_option(opts[:max_output_tokens]),
         {:ok, at} <- fork_at_option(opts[:at]),
         {:ok, override_model} <- fork_model_option(opts),
         {:ok, store} <- fork_store(core, dir),
         {:ok, source} <- Helyx.Store.find(store, source_id),
         {:ok, final_cwd} <- Input.resolve_fork_cwd(cwd_opt, source.cwd),
         effective_only = Input.narrow_tools(source.tools, requested_tools),
         :ok <- maybe_check_model(core, override_model, limit, effective_only),
         plugin_generation = Helyx.Core.PluginState.snapshot!(core).generation,
         {:ok, tools, sources} <- Input.tools(core, effective_only) do
      concurrent = Helyx.Tool.concurrent(tools)

      state = %State{
        id: Id.new(),
        core: core,
        model: nil,
        provider: nil,
        cwd: final_cwd,
        plugin_generation: plugin_generation,
        deadline_ms: State.deadline_ms(core)
      }

      init = Map.merge(modes, %{provider_opts: provider_opts, max_output_tokens: limit})

      fork_opts = [
        at: at,
        cwd: final_cwd,
        model: override_model,
        tools: effective_only,
        requester: self()
      ]

      Server.create(
        %{
          state
          | init: init,
            plugins: %{
              state.plugins
              | model_context: model_context,
                explicit_model_context: model_context
            }
        },
        {tools, concurrent, sources, effective_only, []},
        &Server.Open.fork(
          &1,
          store,
          source_id,
          fork_opts,
          {tools, concurrent, sources},
          effective_only
        )
      )
    end
  end

  defp fork_store(_core, nil), do: {:error, :not_found}
  defp fork_store(core, _dir), do: {:ok, Helyx.Core.store(core)}

  defp fork_at_option(nil), do: {:ok, nil}
  defp fork_at_option(at), do: if(Id.valid?(at), do: {:ok, at}, else: {:error, :unknown_message})

  defp fork_model_option(opts) do
    case Keyword.fetch(opts, :model) do
      :error -> {:ok, nil}
      {:ok, nil} -> {:ok, nil}
      {:ok, model} when is_binary(model) -> {:ok, model}
      {:ok, other} -> {:error, {:invalid_model_ref, inspect(other)}}
    end
  end

  defp maybe_check_model(_core, nil, _limit, _effective_only), do: :ok

  defp maybe_check_model(core, model, limit, effective_only) do
    with {:ok, _} <-
           Input.model(core, model,
             max_output_tokens: limit,
             tools_restricted?: effective_only != nil
           ),
         do: :ok
  end

  defp pick_with_tools(store, core, cwd, pick_opts, requested_tools) do
    case pick_session(store, cwd, pick_opts) do
      {:ok, id, found_cwd} ->
        saved_only = saved_tools(store, id)
        {:ok, id, found_cwd, Input.narrow_tools(saved_only, requested_tools)}

      {:error, _reason} = error ->
        with {:ok, tools, _sources} <- Input.tools(core, requested_tools) do
          _ = Helyx.Tool.concurrent(tools)
          error
        end
    end
  end

  defp saved_tools(store, id) do
    case Helyx.Store.find(store, id) do
      {:ok, %{tools: tools}} -> tools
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
  and `{:error, :invalid_limit}`.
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
  Acks every event of the caller's subscription up to `seq`; passing an event
  acks every 1,024th `seq`. Past 16,384 unacked events, the session ends the
  subscription with `{:helyx_end, ref, :slow}`.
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
  page before it, nil when `older` is 0.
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
  Delivers an answer passing `check_answer/1` to open ask `ask_id` and emits
  `:ask_end`. Unknown, already-answered, or closed asks return
  `{:error, :not_waiting}`.
  """
  @spec answer(t(), String.t(), map()) ::
          :ok
          | {:error,
             :invalid_answer | :not_waiting | :stopping | :persistence_failed | :session_not_found}
  def answer(%__MODULE__{} = session, ask_id, answer) when is_binary(ask_id) do
    with :ok <- check_answer(answer),
         do: call(session, {:answer, ask_id, answer})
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
  `{:error, :text_too_large}`, `{:error, :invalid_utf8}`,
  `{:error, :invalid_origin}`, `{:error, :invalid_mode}`,
  `{:error, :mode_exceeded}`, and `{:error, :queue_full}`. Its message has the
  origin `:user`; product code passes `origin: %{kind: :product, id: id}`.
  `at_most: %{permission_mode: ..., interaction_mode: ...}` refuses the send
  with `{:error, :mode_exceeded}` if the session runs with broader modes.
  `steer/3` and `follow_up/3` take both too.
  The ModelContext plugin of the session can replace a text of the user
  origin (`Helyx.ModelContext.user_text/2`).
  """
  @spec prompt(t(), String.t() | [Message.content_block()], keyword()) ::
          :ok | {:error, :turn_running | send_error()}
  def prompt(%__MODULE__{} = session, content, opts \\ [])
      when (is_binary(content) or is_list(content)) and is_list(opts),
      do: send_user(session, :prompt, content, opts)

  @doc """
  Steers the running turn; with no turn running it starts a turn, like a
  prompt. `:ok` means that the session accepted the steer, which counts with
  the open sent steers to 32 (`{:error, :queue_full}`). The text or content
  blocks take the checks of `prompt/3`. An abort or a failure gives a queued
  steer back in a `:queue_dropped` event, and an unconfirmed one gets a
  `:steer_unconfirmed` event.
  """
  @spec steer(t(), String.t() | [Message.content_block()], keyword()) ::
          :ok | {:error, send_error()}
  def steer(%__MODULE__{} = session, content, opts \\ [])
      when (is_binary(content) or is_list(content)) and is_list(opts),
      do: send_user(session, :steer, content, opts)

  @doc """
  Queues a follow-up prompt to open its own turn after the current turn ends
  normally, or starts a turn immediately when idle. Applies `prompt/3` checks
  and returns `{:error, :queue_full}` when full.
  """
  @spec follow_up(t(), String.t() | [Message.content_block()], keyword()) ::
          :ok | {:error, send_error()}
  def follow_up(%__MODULE__{} = session, content, opts \\ [])
      when (is_binary(content) or is_list(content)) and is_list(opts),
      do: send_user(session, :follow_up, content, opts)

  @doc """
  Compacts the context as a turn with no user message via the provider or
  Compaction plugin. Aborts a running turn first; a concurrent compaction
  returns `{:error, :turn_running}`.
  """
  @spec compact(t(), String.t()) ::
          :ok | {:error, :turn_running | :text_too_large | :invalid_utf8 | :session_not_found}
  def compact(%__MODULE__{} = session, instructions \\ "") when is_binary(instructions),
    do: send_text(session, {:compact, instructions}, instructions)

  defp send_user(session, op, content, opts),
    do:
      with(
        {:ok, origin} <- Input.origin(opts),
        {:ok, at_most} <- Input.at_most(opts),
        {:ok, content} <- validate_user_content(content),
        {:ok, content} <- user_content(session, origin, content, &Call.call/3),
        {:ok, content} <- validate_user_content(content),
        do: call(session, {op, content, origin, at_most})
      )

  defp validate_user_content(text) when is_binary(text) do
    with :ok <- Input.text(text), do: {:ok, text}
  end

  defp validate_user_content(blocks) when is_list(blocks),
    do: Message.Content.validate_user_blocks(blocks)

  defp user_content(_session, %{kind: :product}, content, _call), do: {:ok, content}

  defp user_content(session, %{kind: :user}, text, call) when is_binary(text),
    do: user_text(session, text, call)

  defp user_content(session, %{kind: :user}, blocks, call) when is_list(blocks) do
    case Enum.find_index(blocks, &match?(%Message.Text{}, &1)) do
      nil ->
        {:ok, blocks}

      idx ->
        %Message.Text{text: text} = Enum.at(blocks, idx)

        with {:ok, expanded} <- user_text(session, text, call) do
          {:ok, List.replace_at(blocks, idx, %Message.Text{text: expanded})}
        end
    end
  end

  defp user_text(session, text, call) do
    with {:ok, module, cwd, gen, product?} <- call.(session, :user_text_context, @call_timeout_ms) do
      expand_user_text(session, module, cwd, gen, product?, text)
    end
  end

  defp expand_user_text(session, module, cwd, gen, product?, text) do
    if module != nil and Code.ensure_loaded?(module) and
         function_exported?(module, :user_text, 2) do
      opts = [core: session.core, session_id: session.id, cwd: cwd]

      if product?,
        do: run_product_user_text(session.core, gen, module, text, opts),
        else: {:ok, module.user_text(text, opts)}
    else
      {:ok, text}
    end
  end

  defp run_product_user_text(core, gen, module, text, opts) do
    case module.user_text(text, opts) do
      expanded when is_binary(expanded) ->
        validate_product_user_text(core, gen, module, expanded)

      _other ->
        report_user_text_failure(core, gen, module, :error, {:bad_user_text, module})
    end
  catch
    kind, reason ->
      report_user_text_failure(core, gen, module, kind, reason)
  end

  defp validate_product_user_text(core, gen, module, expanded) do
    case Input.text(expanded) do
      :ok -> {:ok, expanded}
      {:error, :text_too_large} -> {:error, :text_too_large}
      {:error, reason} -> report_user_text_failure(core, gen, module, :error, reason)
    end
  end

  defp report_user_text_failure(core, gen, module, kind, raw) do
    Logger.warning("product plugin #{inspect(module)} failed during user_text (#{kind})")
    safe = sanitize_user_text_reason(kind, raw)
    Helyx.Core.PluginState.report_product_failure(core, gen, module, safe)
    {:error, :product_context_failed}
  end

  defp sanitize_user_text_reason(:error, reason), do: reason
  defp sanitize_user_text_reason(:exit, {tag, _detail}) when is_atom(tag), do: {:exit, tag}
  defp sanitize_user_text_reason(:exit, tag) when is_atom(tag), do: {:exit, tag}
  defp sanitize_user_text_reason(:exit, _other), do: :exit
  defp sanitize_user_text_reason(:throw, _other), do: :throw

  defp send_text(session, request, text),
    do: with(:ok <- Input.text(text), do: call(session, request))

  @doc false
  # Like prompt/steer/follow_up, but returns {:error, {:stopped, reason}} so Helyx.Send can retry.
  @spec send_text(
          t(),
          :prompt | :steer | :follow_up,
          String.t() | [Message.content_block()],
          keyword()
        ) ::
          :ok | {:error, {:stopped, term()}} | {:error, send_error()}
  def send_text(%__MODULE__{} = session, op, content, opts)
      when op in [:prompt, :steer, :follow_up] and (is_binary(content) or is_list(content)) and
             is_list(opts) do
    with {:ok, origin} <- Input.origin(opts),
         {:ok, at_most} <- Input.at_most(opts),
         {:ok, content} <- validate_user_content(content),
         {:ok, content} <- user_content(session, origin, content, &Call.send/3),
         {:ok, content} <- validate_user_content(content) do
      Call.send(session, {op, content, origin, at_most}, @call_timeout_ms)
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
  differ closes so the next turn starts anew.
  Errors: `{:error, :invalid_mode}`, `{:error, :stopping}`, and `{:error, :session_not_found}`.
  """
  @spec set_mode(t(), keyword()) :: :ok | {:error, :invalid_mode | :stopping | :session_not_found}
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
  Delivers an external tool result to a durably suspended tool call identified
  by `token`. The result must be `{:ok | :error, content}` or a 3-tuple with
  checked UI blocks (same contract as `Helyx.Tool.run/2`). When all parked
  items of the suspended turn are resolved, the original turn resumes cleanly.
  """
  @spec deliver_result(t(), String.t(), term()) ::
          :ok
          | {:error,
             :not_suspended
             | :stopping
             | :unknown_token
             | :expired
             | :invalid_result
             | :persistence_failed
             | :session_not_found}
  def deliver_result(%__MODULE__{} = session, token, result) when is_binary(token) do
    with {:ok, normalized} <- Helyx.Session.Suspension.validate_delivery_result(result) do
      call(session, {:deliver_result, token, normalized})
    end
  end

  @doc """
  Aborts the turn, or the wait after it. A running turn ends at once as
  `:aborted`, each open tool call gets an `aborted` error result, and queued
  texts go back in a `:queue_dropped` event before `turn_end`; the call waits
  until the end of the wait. An unconfirmed resource release returns `:ok` and
  gives a `:notice`.
  """
  @spec abort(t()) :: :ok | {:error, :session_not_found | :persistence_failed | :stopping}
  def abort(%__MODULE__{} = session), do: call(session, :abort, :infinity)

  defp call(session, request, timeout \\ @call_timeout_ms),
    do: Call.call(session, request, timeout)
end
