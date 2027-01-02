defmodule Helyx.Hook do
  @max_limit_ms 600_000

  @moduledoc """
  Checks before and after each Helyx tool call, and before a session settles.

  A hook plugin implements one or more optional hook points plus `limit/1` or
  `limit/2`. Core refuses a hook plugin with no point (`{:no_hook_point,
  module}`). Hooks at a point run in plugin registration order. Raises, throws,
  exits, timeouts past `limit`, or out-of-contract returns fail the hook.

  Each hook runs in its own Task with the call context (`Helyx.Tool.context/0`),
  may hold OS resources via `Helyx.Tool.hold/1` and optional `release/3`, and
  (for `before_tool` and `after_tool`) may ask clients via `ask/1`. For
  `before_settle`, `tool` and `call_id` are `nil` and `ask/1` returns
  `{:error, :not_running}`. Every `before_tool` allow, deny, or failure and every
  `after_tool`/`before_settle` replace, continue, or failure is persisted as a
  `hook` entry in `Helyx.Store`; `:pass`, `:keep`, and `:settle` are not written.
  """

  @type point :: :before_tool | :after_tool | :before_settle
  @type call :: %{
          required(:tool) => String.t(),
          required(:arguments) => map(),
          required(:cwd) => String.t() | nil,
          required(:session_id) => String.t(),
          required(:turn_id) => String.t(),
          required(:call_id) => String.t(),
          required(:execution_id) => String.t(),
          required(:message_id) => String.t() | nil,
          required(:provider) => String.t() | nil,
          required(:answer) => map() | nil,
          optional(:parent_call_id) => String.t() | nil,
          optional(:parent_execution_id) => String.t() | nil
        }
  @type result :: {:ok | :error, String.t()}
  @type settle :: %{
          required(:session_id) => String.t(),
          required(:turn_id) => String.t(),
          optional(:last_user_id) => String.t(),
          required(:stop_reason) => Helyx.Message.stop_reason(),
          required(:cwd) => String.t() | nil
        }

  @doc """
  Before a call runs. A deny ends the chain, and the call does not run. A
  failed hook denies the call.

  Return `:pass` from observer-only hooks so they neither decide the call nor
  write an audit entry. For Helyx-owned tools (`provider: nil`), an all-`:pass`
  chain runs the tool; for provider-owned tool approvals (`provider != nil`),
  at least one hook must explicitly return `:allow` or `{:allow, reason}` or
  the call is denied.

  A hook may return `{:suspend, ask_request}` or `{:suspend, ask_request, ttl_ms: ms}`
  to durably park the call awaiting `Helyx.Session.answer/3` (surviving `IdleStop`
  unload and server restart). When answered, Core persists the answer for this hook
  and re-runs `before_tool/1` from the top, passing each hook its own prior answer
  in `input.answer` (`nil` if unanswered):

      def before_tool(input) do
        case input.answer do
          %{"decision" => "allow"} -> :allow
          %{"decision" => "deny", "reason" => r} -> {:deny, r}
          nil -> {:suspend, %{"prompt" => "Approve \#{input.tool}?"}}
          _other -> {:deny, "rejected"}
        end
      end
  """
  @type before_tool_result ::
          :allow
          | {:allow, String.t()}
          | :pass
          | {:deny, String.t()}
          | {:suspend, map()}
          | {:suspend, map(), [{:ttl_ms, pos_integer()}]}

  @callback before_tool(call()) :: before_tool_result()

  @doc """
  After a call. Each hook gets the result that the hook before it left. A
  failed hook keeps the result, and the session emits a `:notice`.
  """
  @callback after_tool(%{required(:result) => result(), optional(atom()) => term()}) ::
              :keep | {:replace, result()}

  @doc """
  After a turn that ended `done`, not a compaction, before the session
  takes its queues; `cwd` is the session's folder. The first continue ends
  the chain and starts the next turn with `text`, at most the bytes of a
  client text, as a user message whose origin is
  `%{kind: :hook, id: inspect(module)}`. A failed hook is a `:notice`, and
  the chain goes on; with no continue the session settles. At most 8 turns
  in a row start from a continue; a client message resets the count. Core
  refuses a plugin whose name is over the bytes of an origin id
  (`{:invalid_hook_name, module}`).
  """
  @callback before_settle(settle()) :: :settle | {:continue, String.t()}

  @doc """
  The limit of the hook at a point, in ms from 1 to #{@max_limit_ms}. Core
  reads it once at its start (preferring `limit/2` with Core's `plugin_config`
  when exported, else `limit/1`); a bad limit refuses the plugin
  (`{:invalid_hook_limit, module}`).
  """
  @callback limit(point()) :: pos_integer()
  @callback limit(point(), config :: %{atom() => term()}) :: pos_integer()
  @callback release(handles :: [term()], mode :: :deliver | :cancel, deadline :: integer()) ::
              [term()]

  @optional_callbacks before_tool: 1,
                      after_tool: 1,
                      before_settle: 1,
                      limit: 1,
                      limit: 2,
                      release: 3

  @doc false
  def max_limit_ms, do: @max_limit_ms

  @doc false
  @spec points() :: [point()]
  def points, do: [:before_tool, :after_tool, :before_settle]

  @doc """
  Asks the clients of the session from a hook Task, as `Helyx.Tool.ask/1`
  does from a call Task. Another caller than a hook Task of a running call,
  a `before_settle` hook too, gets `{:error, :not_running}`. The session
  ends the ask with the outcome `:ended` when the hook Task ends, so a hook
  killed at its limit leaves no question open.
  """
  @spec ask(map()) :: {:ok, map()} | {:error, :no_client | :not_running}
  def ask(request), do: Helyx.Session.Ask.ask(:hook, request)
end
