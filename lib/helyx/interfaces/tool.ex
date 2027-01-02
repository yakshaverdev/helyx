defmodule Helyx.Tool do
  @moduledoc """
  A tool the model can call, run in the session's working directory.

  A tool plugin implements `name/0`, `description/0`, `parameters/0`, and
  `run/2`; a dynamic tool source implements `source/1` instead of the first
  three. Core refuses any other plugin at start with
  `{:invalid_tool_plugin, module}`.

  `context/0`, `ask/1`, `transcript/0`, and background runs (`background/0`,
  `started/1`) are scoped to a running call. A background run outlives a normal
  turn end, is revoked on turn abort or failure, and stops when the session
  stops.
  """

  alias Helyx.Session.ToolSpecs

  @type spec :: %{name: String.t(), description: String.t(), parameters: map()}

  @doc "What the model calls."
  @callback name() :: String.t()
  @callback description() :: String.t()

  @doc "A JSON schema map with string keys."
  @callback parameters() :: map()

  @doc """
  Runs a call with the decoded argument map and working directory, returning
  text or a non-empty list of portable `Helyx.Message` content blocks
  (`Text`, `Data`, `Image`, `FileRef`) that the model sees. `{:error, content}`
  marks an error result; raises are reported the same way.
  `{:ok, content, ui_blocks}` and `{:error, content, ui_blocks}` attach up to
  #{Helyx.UIBlock.max_result_blocks()} client-only UI blocks (`Helyx.UIBlock`)
  that must pass `Helyx.UIBlock.check_list/1`. The session normalizes result
  text to valid UTF-8 and truncates over `Helyx.Message.max_result_bytes/0`
  (`Helyx.Message.cut_result/1`), and turns oversized `Data`/`Image` or
  credential-bearing `FileRef` blocks into explicit omission notices without
  truncating JSON.
  """
  @type suspend_opt :: {:ttl_ms, pos_integer()} | {:ask, map()}
  @type run_result ::
          {:ok | :error, String.t() | [Helyx.Message.content_block()]}
          | {:ok | :error, String.t() | [Helyx.Message.content_block()], [Helyx.UIBlock.t()]}
          | {:suspend, token :: String.t(), metadata :: map()}
          | {:suspend, token :: String.t(), metadata :: map(), [suspend_opt()]}

  @callback run(arguments :: map(), cwd :: String.t() | nil) :: run_result()

  @doc """
  Optional. Called when a durably suspended tool call receives an external
  result (`Helyx.Session.deliver_result/3`) or durable ask answer
  (`Helyx.Session.answer/3`), including after `IdleStop` unload or server
  restart. Runs with `context/0` restored to the original `execution_id`,
  `turn_id`, `message_id`, and `call_id`. May return a final result or suspend
  again (every suspension token must be unique across the entire session,
  including when the same call suspends again).

  Because an accepted delivery is durably persisted before completion,
  `resume/3` may run again after a crash or restart before its result commits,
  so any external effect in `resume/3` must be idempotent (keyed on
  `context/0`'s durable `execution_id`). When omitted, delivered results are
  recorded directly and ask answers are JSON-encoded as `{:ok, json}`.
  """
  @callback resume(
              token :: String.t(),
              delivery ::
                {:result,
                 {:ok | :error, String.t() | [Helyx.Message.content_block()]}
                 | {:ok | :error, String.t() | [Helyx.Message.content_block()],
                    [Helyx.UIBlock.t()]}}
                | {:answer, map()},
              cwd :: String.t() | nil
            ) :: run_result()

  @doc """
  Optional. Runs once per session start or resume, in the caller, before
  any file or process is created (`check_available/1`): a tool that needs
  something from the system reports it missing there, the session fails to
  start with a clear error, and no call fails later for it.
  """
  @callback check() :: :ok | {:error, String.t()}

  @doc """
  Optional. Returns `true` when calls of this tool may overlap with other
  concurrent tool calls (up to 8 concurrent calls per turn); non-concurrent
  calls run alone.
  """
  @callback concurrent?() :: boolean()

  @doc """
  Optional, for a tool that holds an OS resource with `hold/1` before starting
  external work. Called on call delivery (`:deliver`) and turn abort
  (`:cancel`) with a monotonic ms `deadline` the callback must not exceed;
  unconfirmed handles returned by `release/3` remain tracked. Plugins must also
  free resources if their Task dies without a release.
  """
  @callback release(handles :: [term()], mode :: :deliver | :cancel, deadline :: integer()) ::
              [term()]

  @doc """
  A tool source: its source process puts the tools that it learns at run
  time (`announce/1`, `put_tools/2`, `launch/1`), and its `run/2` runs each
  of them. Its process traps exits, and Core kills it when its hands end;
  any other exit signal but a kill is a message, and the source must end
  at an `{:EXIT, pid, reason}` of a pid that is no server Task of its own.
  A tool call finds and activates the deferred tools of the sources with
  `deferred/2` and `activate/1`.
  """
  @callback source(%{core: Helyx.Core.name(), session_id: String.t(), cwd: String.t() | nil}) ::
              term()

  @doc """
  Optional. A JSON schema map with string keys describing structured JSON output
  returned in `run/2`. Callers such as `codemode` decode JSON results only when
  a tool declares an output schema.
  """
  @callback output_schema() :: map()

  @optional_callbacks name: 0,
                      description: 0,
                      parameters: 0,
                      output_schema: 0,
                      source: 1,
                      check: 0,
                      resume: 3
  @optional_callbacks concurrent?: 0, release: 3

  @doc """
  Builds the spec of each registered tool, checks it, and returns the tools
  sorted by name. The session calls this once at start, so the spec
  callbacks run once per session, and every provider call uses the checked
  value.

  A name is 1 to 52 bytes of ASCII letters, digits, `_`, and `-`; a
  description is valid UTF-8; `parameters` is a string-keyed map accepted by
  `Helyx.Message.encoded_size/1`. Violations return
  `{:error, {:bad_tool_spec, label}}` (using the name if valid, else the
  module) or `{:error, {:duplicate_tool_name, name}}`. Exceptions while
  building specs propagate to the caller. With `only`, keeps only the named
  tools after validation.
  """
  @spec specs(Helyx.Core.name(), [String.t()] | nil) ::
          {:ok, [{module(), spec()}]}
          | {:error, {:bad_tool_spec, String.t()} | {:duplicate_tool_name, String.t()}}
  def specs(core, only \\ nil), do: ToolSpecs.specs(core, only)

  @doc false
  def source?(plugin), do: function_exported?(plugin, :source, 1)

  @doc """
  Runs the optional `check/0` of each tool in order and stops at the first
  failure: `{:error, {:tool_unavailable, name, reason}}`. Any other value
  but `:ok` raises in the caller.
  """
  @spec check_available([{module(), spec()}]) ::
          :ok | {:error, {:tool_unavailable, String.t(), String.t()}}
  def check_available(tools), do: ToolSpecs.check_available(tools)

  @doc """
  Returns the names of tools whose optional `concurrent?/0` returns `true`
  (defaults to `false`). Raises on non-boolean returns.
  """
  @spec concurrent([{module(), spec()}]) :: MapSet.t(String.t())
  def concurrent(tools), do: ToolSpecs.concurrent(tools)

  @doc false
  def name?(value), do: ToolSpecs.name?(value)

  @doc """
  Holds an opaque handle of a resource that a tool call or a provider
  process created, with the hands that run it: they keep it outside the
  Task and give it to the plugin's `release/3` at the end of the call or of
  its turn, at the end of a provider process, and at the stop of the
  session. Once a release leaves a handle unconfirmed, the hands refuse
  every later tool call. A
  resource whose holder dies with no release is freed by the plugin at its
  own death. Returns only when the hands hold the handle; exits
  outside the hands, and raises for a plugin with no `release/3`.
  """
  @spec hold(term()) :: :ok
  def hold(handle) do
    case GenServer.call(Process.get(:helyx_session), {:hold, handle}, :infinity) do
      :ok -> :ok
      :no_release -> raise ArgumentError, "a tool without release/3 cannot hold a resource"
    end
  end

  @doc """
  Ends the hold of handles whose resources the caller released itself with
  its own `release/3`, such as the program of a provider process that
  another program replaced; only handles that the release confirmed go. A
  handle that the caller does not hold changes nothing. Exits outside the session.
  """
  @spec unhold([term()]) :: :ok
  def unhold(handles) when is_list(handles) do
    GenServer.call(Process.get(:helyx_session), {:unhold, handles}, :infinity)
  end

  @doc """
  Returns the context of the calling tool or hook Task: its Core, session id,
  modes, `max_output_tokens`, tool names, active `tool`, `call_id`, Core-owned
  `execution_id`, `turn_id`, and originating assistant `message_id` (`tool`,
  `call_id`, `execution_id`, and `message_id` are `nil` for `before_settle`
  hooks while `turn_id` is the settled turn id; `message_id` is `nil` for
  unmapped harness `/mcp` calls that lack a stored assistant message), turn
  `model` ref, `:provider_opts`, `model_context` plugin, and `source` pid (or
  `nil`). Raises outside a tool or hook Task.

  In persisted sessions (`:sessions_dir` set), `execution_id` is written to
  `Helyx.Store` before the tool or approval hook runs (refusing to execute if
  persistence has failed) and is recoverable after a process crash
  (`Helyx.Store.load_session/3` and `Helyx.Session.Transcript.repair/2`).
  Note that SQLite runs in WAL mode with `synchronous = NORMAL` (OS power loss
  can roll back recent commits), and forked sessions retain the execution IDs
  of their copied prefix. Explicit in-memory sessions (`:sessions_dir` unset)
  populate `execution_id` in-process without durability across restarts.
  """
  @spec context() :: %{
          required(:core) => Helyx.Core.name(),
          required(:session_id) => String.t(),
          required(:permission_mode) => Helyx.Session.permission_mode(),
          required(:interaction_mode) => Helyx.Session.interaction_mode(),
          required(:max_output_tokens) => pos_integer() | nil,
          required(:tools_restricted?) => boolean(),
          required(:tools) => [String.t()],
          required(:tool) => String.t() | nil,
          required(:call_id) => String.t() | nil,
          required(:execution_id) => String.t() | nil,
          required(:turn_id) => String.t() | nil,
          required(:message_id) => String.t() | nil,
          optional(:parent_call_id) => String.t() | nil,
          optional(:parent_execution_id) => String.t() | nil,
          required(:model) => String.t(),
          required(:provider_opts) => keyword(),
          required(:model_context) => module() | nil,
          required(:source) => pid() | nil
        }
  def context do
    case Process.get(:helyx_call) do
      %{} = context -> context
      nil -> raise ArgumentError, "context/0 runs only in a tool call"
    end
  end

  @doc """
  Asks session clients and waits for the first `Helyx.Session.answer/3` JSON
  object. Emits `request` (a JSON object of at most
  #{Helyx.Session.Ask.max_request_bytes()} bytes) in an `:ask` event with a new
  `ask_id`, `call_id`, and tool name. Returns `{:error, :no_client}` when no
  subscriber can answer and `{:error, :not_running}` outside a running call
  Task. No timeout; turn end cancels the ask. Requests with a `"kind"` key are
  input UI blocks and must pass `Helyx.UIBlock.envelope?/1`. Raises on invalid
  requests or outside a call.
  """
  @spec ask(map()) :: {:ok, map()} | {:error, :no_client | :not_running}
  def ask(request), do: Helyx.Session.Ask.ask(:tool, request)

  @doc """
  Returns the messages of the session of the calling Task of the hands as
  the session holds them: from the first message that its stored summary
  keeps (`Helyx.Summary.kept/2`), or all of them. The result of an earlier
  call of the same assistant message can be missing. The call exits when the
  session ends or outside the hands.
  """
  @spec transcript() :: [Helyx.Message.t()]
  def transcript, do: GenServer.call(Process.get(:helyx_session), :transcript, :infinity)

  @doc """
  Takes a place for a background run of the calling tool call, before its
  external work starts: the id of the run and the session's background
  folder, mode `0700`, which the session deletes at its stop. `{:error,
  text}` when the 16 places are taken, the folder cannot be made, or the
  caller is no tool call. A second call gives a new id in the same place. A
  run that gave its start answer keeps its place until a turn takes its
  end; any other call frees it when its Task ends. Exits outside the hands.
  """
  @spec background() :: {:ok, %{id: String.t(), dir: String.t()}} | {:error, String.t()}
  def background do
    with {:ok, _place} = place <-
           GenServer.call(Process.get(:helyx_session), :background, :infinity) do
      Process.put(:helyx_place, true)
      place
    end
  end

  @doc """
  Returns the calling session's background output folder, or `nil` outside the
  hands. Does not create the folder or take a background place.
  """
  @spec background_dir() :: String.t() | nil
  def background_dir, do: Process.get(:helyx_background_dir)

  @doc """
  Emits an ephemeral, coalesced progress update (`:tool_execution_update`) for
  the calling tool call. Never persisted to `Helyx.Store` and never sent to the
  model.

  Accepts a text binary (replaceable tail, bounded to
  #{Helyx.Session.Progress.max_text_bytes()} bytes of valid UTF-8) or a keyword
  list / map with optional keys:

    * `:text` – replaceable live text snapshot (bounded to #{Helyx.Session.Progress.max_text_bytes()} UTF-8 bytes)
    * `:append` – incremental chunk appended to a process-local rolling #{Helyx.Session.Progress.max_text_bytes()}-byte UTF-8 tail
    * `:ui_blocks` – replaceable list of up to #{Helyx.UIBlock.max_result_blocks()} validated `Helyx.UIBlock` maps

  `:text` and `:append` are mutually exclusive. Each update replaces the call's
  current ephemeral progress snapshot. Argument shape is validated even outside
  a running tool call; emission is a no-op outside a running call or after
  `started/1` detaches to a background run.
  """
  @spec progress(String.t() | keyword() | map()) :: :ok
  def progress(update), do: Helyx.Session.Progress.emit_from_task(update)

  @doc """
  Delivers the start answer of a background run: runs `after_tool` hooks on
  `text`, records the result for the call, and detaches the Task from the turn
  (turn abort or failure still revokes it). Subsequent `ask/1` calls return
  `{:error, :not_running}`, while the Task continues until it returns or
  crashes. Raises outside a tool call with a `background/0` place.
  """
  @spec started(String.t()) :: :ok
  def started(text) when is_binary(text) do
    result = Helyx.Session.Runs.Chain.after_start({:ok, text})

    case GenServer.call(Process.get(:helyx_session), {:started, result}, :infinity) do
      :ok ->
        Process.delete(:helyx_progress)
        Process.delete(:helyx_progress_tail)
        :ok

      :no_place ->
        raise ArgumentError, "started/1 needs a place from background/0"
    end
  end

  @max_nested_result_bytes 1_048_576

  @doc "Maximum byte size of a nested tool call result."
  @spec max_nested_result_bytes() :: pos_integer()
  def max_nested_result_bytes, do: @max_nested_result_bytes

  @doc """
  Starts a nested tool call from a running non-concurrent tool call and returns
  a ref immediately. The caller receives `{ref, {:ok | :error | :denied, text}}`.
  One `:denied` result cancels all sibling nested calls and blocks later nested
  calls from that root.

  Pass `source: nil | module()` and/or `group: nil | String.t()` in `opts` to
  require that the resolved tool matches that source and group at dispatch time.
  """
  @spec start_call(String.t(), map(), keyword()) :: reference()
  def start_call(name, arguments, opts \\ [])
      when is_binary(name) and is_map(arguments) and is_list(opts) do
    context()
    expected_source = Keyword.get(opts, :source, :any)
    expected_group = Keyword.get(opts, :group, :any)

    unless expected_source == :any or is_nil(expected_source) or is_atom(expected_source),
      do: raise(ArgumentError, "start_call :source must be :any, nil, or a module")

    unless expected_group == :any or is_nil(expected_group) or is_binary(expected_group),
      do: raise(ArgumentError, "start_call :group must be :any, nil, or a string")

    ref = make_ref()

    send(
      Process.get(:helyx_session),
      {:runs_nested_call, ref, self(), name, arguments, {expected_source, expected_group}}
    )

    ref
  end

  @doc """
  Starts `fun` in a server Task of the session, from a source process, and
  returns a ref at once. The session answers `{ref, {:ok, pid}}`, or `{ref,
  {:error, :unconfirmed | :too_many_tasks}}` (16 server Tasks per source).
  The Task links to its source before `fun` runs and does not trap exits;
  its `hold/1` handles go to the plugin's `release/3` when it ends, then
  the source gets `{ref, :released, :ok | :unconfirmed}`. Exits outside a source.
  """
  @spec launch((-> term())) :: reference()
  def launch(fun) when is_function(fun, 0) do
    source!()
    ref = make_ref()
    send(Process.get(:helyx_session), {:runs_launch, ref, self(), fun})
    ref
  end

  @doc """
  Names every group of the calling source once, before `put_tools/2`: a
  list of distinct strings of 1 to 64 bytes of UTF-8, each `:starting`.
  Returns `{:ok, kept}`, sorted: the room that earlier announces left of
  the session's 64 groups takes the first by name, and a notice names the
  rest that fit in it and counts all. A put of a group not kept, a second
  call, a bad list, and a call outside a source exit the caller.
  """
  @spec announce([String.t()]) :: {:ok, [String.t()]}
  def announce(groups), do: source_call({:announce, groups})

  @doc """
  Updates a kept tool group with `:starting`, `{:ok, entries}`, or
  `{:error, text}` (`:starting` and errors clear its entries). Each entry is
  `%{name:, description:, parameters:, exposure: :direct | :deferred}`. Entries
  violating bounds are skipped with a notice, as is an entire group that would
  push the session past 1,024 source entries. Invalid arguments, unkept groups,
  or calls outside a source process exit the caller.
  """
  @spec put_tools(String.t(), :starting | {:ok, [map()]} | {:error, String.t()}) :: :ok
  def put_tools(group, value), do: source_call({:put_tools, group, value})

  @doc """
  From a source process: emits valid UTF-8 `text` (truncated to 2,000 bytes) as
  a `:notice` event with `turn_id: nil` for group-independent diagnostics such
  as rejected config. Invalid arguments or calls outside a source process exit
  the caller.
  """
  @spec notice(String.t()) :: :ok
  def notice(text), do: source_call({:notice, text})

  @doc """
  From a tool call or hook: returns all live fixed and source tools in the
  session with their schemas, optional `output_schema`, `group`, and
  `concurrent?` flag, without activating deferred tools.
  """
  @spec catalog() :: map()
  def catalog do
    context()
    GenServer.call(Process.get(:helyx_session), :tool_catalog, :infinity)
  end

  @doc """
  From a tool call or a hook: the sources' tools `version`, their deferred
  `entries` (`name`, `description`, `parameters`, `group`), the `activated`
  names, the `groups` (`group`, `state`, `tools` count), and the `pending`
  sources. At once when the version is past `version`, it is nil, or 32
  callers wait; else at the next change, or after `wait_ms`, at most 30,000.
  """
  @spec deferred(non_neg_integer() | nil, non_neg_integer()) :: map()
  def deferred(version, wait_ms)
      when (is_nil(version) or is_integer(version)) and is_integer(wait_ms) and wait_ms >= 0 do
    context()
    request = {:deferred, version, min(wait_ms, 30_000)}
    GenServer.call(Process.get(:helyx_session), request, :infinity)
  end

  @doc """
  From a tool call or hook: activates registered deferred tools among `names`
  (best first) and returns the activated list, emitting a `tools_change` entry
  and event on change. Past 32 names or 65,536 bytes of specs, the oldest (or
  lowest-ranked within a call) drop. Raises unless `names` is a list of at most
  1,024 strings.
  """
  @spec activate([String.t()]) :: [String.t()]
  def activate(names) do
    context()

    unless is_list(names) and length(names) <= 1_024 and Enum.all?(names, &is_binary/1),
      do: raise(ArgumentError, "activate/1 takes a list of at most 1,024 names")

    GenServer.call(Process.get(:helyx_session), {:activate, names}, :infinity)
  end

  defp source_call(request) do
    source!()

    case GenServer.call(Process.get(:helyx_session), request, :infinity) do
      :error -> exit({:bad_source_call, elem(request, 0)})
      reply -> reply
    end
  end

  defp source!, do: if(Process.get(:helyx_source), do: :ok, else: exit(:not_a_tool_source))
end
