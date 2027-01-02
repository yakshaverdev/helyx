defmodule Helyx.Provider do
  @moduledoc """
  Produces assistant messages for a session. `id/0` names the prefix in a model
  ref such as `fake/echo`. A provider serving multiple prefixes defines
  `ids/1` (receiving Core's `plugin_config` map) or `ids/0` instead; Core calls
  it once at start. Every `init/3` receives the matched prefix in
  `:provider_id`.

  Protocol rules every provider follows:

    * A steer is taken at most once. The session accepts it on the first
      `{:user_message, steer_id}` event and drops unknown or duplicate ids.
    * A tool call or tool request with an empty id fails the turn.
    * Providers report `:max_tokens` or `:refused` stop reasons when their wire
      protocol exposes them (`Helyx.Provider.Codex` reports neither).
    * Tool call and tool request arguments must be maps; non-map arguments fail
      the turn and redact raw text to `%{}` in the error.
    * Stateful providers answer `{:compact, ...}` with `:ok` and emit
      `{:compaction, tokens_before, tokens_after}`; stateless providers answer
      `:unsupported`.
    * Providers requesting approval for native tool calls emit
      `{:approval, approval_id, call_id}` where `approval_id` is 1..256 bytes of
      valid UTF-8 unique among pending turn requests and `call_id` names an open
      native call. The session answers each request at most once with
      `{:approval, turn_id, approval_id, :allow | {:deny, reason}}` unless the
      provider process is stopped first.
    * Providers may pass an optional `origin_call_id` as the 5th element of
      `{:tool_request, call_id, name, arguments, origin_call_id}` to join a
      bridged `/mcp` call to its harness `tool_call` ID without colliding with
      approval ownership, emit `{:mcp_call_open, call_id}` for open harness MCP
      calls until joined, and echo `{:tool_result, call_id, execution_id, result}`
      (or `:unjoined` for an unjoined harness MCP echo) for exact correlation.
  """

  @type stop_reason :: Helyx.Message.stop_reason()

  @type stream_event ::
          {:text_delta, String.t()}
          | {:thinking_delta, String.t()}
          | {:tool_call, Helyx.Message.ToolCall.t()}
          | {:done, %{stop_reason: stop_reason(), usage: Helyx.Usage.t() | nil}}
          | {:error, term()}
          | {:message_end, stop_reason(), Helyx.Usage.t() | nil}
          | {:tool_result, String.t(),
             {:ok | :error, String.t() | [Helyx.Message.content_block()]}}
          | {:tool_result, String.t(), String.t() | :unjoined,
             {:ok | :error, String.t() | [Helyx.Message.content_block()]}}
          | {:resume_id, String.t(), non_neg_integer()}
          | {:user_message, String.t()}
          | {:compaction, tokens_before :: non_neg_integer() | nil,
             tokens_after :: non_neg_integer() | nil}
          | {:tool_request, call_id :: String.t(), name :: String.t(),
             arguments :: map() | String.t()}
          | {:tool_request, call_id :: String.t(), name :: String.t(),
             arguments :: map() | String.t(), origin_call_id :: String.t() | :unjoined}
          | {:mcp_call_open, call_id :: String.t()}
          | {:approval, approval_id :: String.t(), call_id :: String.t()}
          | :suspended
          | :turn_start

  @typedoc "The ref of a request from Core, for its reply."
  @type from :: reference()

  @type request ::
          {:turn, turn_id :: String.t(), Helyx.Context.t()}
          | {:compact, turn_id :: String.t(), instructions :: String.t()}
          | {:steer, turn_id :: String.t(), steer_id :: String.t(), text :: String.t()}
          | {:interrupt, turn_id :: String.t()}
          | {:tool_result, turn_id :: String.t(), call_id :: String.t(),
             execution_id :: String.t() | nil,
             {:ok | :error, String.t() | [Helyx.Message.content_block()]}}
          | {:tool_suspended, turn_id :: String.t(), call_id :: String.t()}
          | {:context, turn_id :: String.t(), {:ok, Helyx.Context.t()} | {:error, term()}}
          | {:approval, turn_id :: String.t(), approval_id :: String.t(),
             :allow | {:deny, reason :: String.t()}}
          | :close
          | :idle_close

  @type action ::
          {:event, turn_id :: String.t(), stream_event()}
          | {:reply, from(), term()}
          | {:need_context, turn_id :: String.t()}

  @doc """
  Finds the provider plugin whose id matches a model ref prefix. It reads the
  ids that Core checked at start and calls no plugin code.
  """
  @spec find(Helyx.Core.name(), String.t()) ::
          {:ok, module()} | {:error, {:unknown_provider, String.t()}}
  def find(core, id) do
    with :error <- Map.fetch(Helyx.Core.provider_ids(core), id),
         do: {:error, {:unknown_provider, id}}
  end

  @callback id() :: String.t()
  @callback ids() :: [String.t(), ...]
  @callback ids(config :: %{atom() => term()}) :: [String.t(), ...]
  @callback max_output_tokens?() :: boolean()

  @doc """
  Optional. Whether the provider runs native tools outside Helyx's tool
  registry. Defaults to `true` (fail-closed) when omitted so providers that do
  not explicitly enforce Helyx `tools:` restrictions are refused for
  tool-restricted sessions. Model providers using `Helyx.Provider.Loop` define
  `false` automatically.
  """
  @callback native_tools?() :: boolean()
  @callback release(
              handles :: [term()],
              mode :: :deliver | :cancel,
              deadline :: integer()
            ) ::
              [term()]

  @callback init(model :: String.t(), tools :: [Helyx.Tool.spec()], opts :: keyword()) ::
              {:ok, state :: term()} | {:error, term()}
  @callback request(request(), from(), state :: term()) :: {:ok, [action()], term()}
  @callback info(msg :: term(), state :: term()) ::
              {:ok, [action()], term()}
              | {:stop, reason :: term(), term()}
              | {:stop, reason :: term(), [action()], term()}

  @doc """
  Optional. Whether the provider supports durable mid-turn suspension and
  resumption from the persisted transcript (`false` by default; `true` for
  `Helyx.Provider.Loop`).
  """
  @callback suspendable?() :: boolean()

  @doc "Returns whether `module` declares durable mid-turn suspension support."
  @spec suspendable?(module()) :: boolean()
  def suspendable?(module) when is_atom(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :suspendable?, 0) and
      module.suspendable?() == true
  end

  @optional_callbacks id: 0,
                      ids: 0,
                      ids: 1,
                      release: 3,
                      max_output_tokens?: 0,
                      native_tools?: 0,
                      suspendable?: 0
end
