defmodule Helyx.Session.Server.State do
  @moduledoc false

  alias Helyx.Session.{Input, Limits, ProviderRequest, Queue, Turn}
  alias Helyx.Session.Server.Flow

  @enforce_keys [:id, :core, :model, :provider, :cwd]

  @provider_reply_ms 2_000
  @prepare_ms 10_000
  def prepare_ms, do: @prepare_ms
  @turn_inactivity_ms 900_000
  def turn_inactivity_ms, do: @turn_inactivity_ms

  @deadline_ms %{
    prepare: @prepare_ms,
    open: 25_000,
    idle_stop: nil,
    turn_inactivity: @turn_inactivity_ms
  }
  @provider_close_ms 5_000
  def provider_close_ms, do: @provider_close_ms

  # provider_ms and deadline_ms are test seams.
  defstruct [
    :id,
    :instance_id,
    :core,
    :model,
    :provider,
    :cwd,
    :parent,
    :hands,
    :background_dir,
    {:save, :never},
    :sync,
    plugins: %{model_context: nil, compaction: nil, memory: nil},
    registry: %Helyx.Session.ToolRegistry{},
    sources: %{},
    init: %{
      provider_opts: [],
      max_output_tokens: nil,
      permission_mode: :full_access,
      interaction_mode: :default,
      effort: nil,
      limits: %Limits{}
    },
    transcript: [],
    subscribers: %{},
    ring: %Helyx.Session.Ring{},
    phase: %Flow.Idle{},
    queue: %Queue{},
    resume_ids: %{},
    provider_ms: %{
      reply: @provider_reply_ms,
      close: @provider_close_ms,
      idle: 1_800_000
    },
    deadline_ms: @deadline_ms,
    idle: nil,
    idle_stop: nil,
    pending_compact: nil,
    summary: nil,
    summary_call: nil,
    compacted: nil,
    stopper: nil,
    fed: nil
  ]

  @type t :: %__MODULE__{
          id: String.t(),
          instance_id: String.t() | nil,
          core: Helyx.Core.name(),
          model: Helyx.ModelRef.t(),
          provider: module(),
          cwd: Path.t() | nil,
          parent: Helyx.Sessions.Live.parent(),
          hands: pid() | nil,
          background_dir: Path.t() | nil,
          save: :never | {:saving, Helyx.Store.t()} | {:stopped, non_neg_integer()},
          plugins: %{
            model_context: module() | nil,
            compaction: module() | nil,
            memory: module() | nil
          },
          sync: pid() | {:replay, [Helyx.Message.t()]} | nil,
          registry: Helyx.Session.ToolRegistry.t(),
          sources: %{pid() => module()},
          init: %{
            provider_opts: keyword(),
            max_output_tokens: pos_integer() | nil,
            permission_mode: Helyx.Session.permission_mode(),
            interaction_mode: Helyx.Session.interaction_mode(),
            effort: String.t() | nil,
            limits: Limits.t()
          },
          transcript: [Helyx.Message.t()],
          subscribers: %{
            pid() => {reference(), reference(), non_neg_integer(), boolean(), boolean()}
          },
          ring: Helyx.Session.Ring.t(),
          phase: Flow.t(),
          queue: Queue.t(),
          resume_ids: %{String.t() => Helyx.Session.Transcript.label()},
          provider_ms: %{reply: pos_integer(), close: pos_integer(), idle: pos_integer()},
          deadline_ms: %{
            prepare: pos_integer(),
            open: pos_integer(),
            idle_stop: pos_integer() | nil,
            turn_inactivity: pos_integer() | nil
          },
          idle: reference() | nil,
          idle_stop: reference() | nil,
          pending_compact: String.t() | nil,
          summary: Helyx.Summary.t() | nil,
          summary_call: Helyx.Session.Server.Summary.t() | nil,
          compacted: Helyx.Session.Totals.compaction() | nil,
          stopper: GenServer.from() | nil,
          fed: {String.t(), boolean(), Helyx.ModelRef.t()} | nil
        }

  @spec deadline_ms(Helyx.Core.name()) :: map()
  def deadline_ms(core) do
    %{
      @deadline_ms
      | idle_stop: Helyx.Core.config(core, :idle_stop_ms),
        turn_inactivity: Helyx.Core.config(core, :turn_inactivity_ms)
    }
  end

  def ask(state, pid, req, key), do: ProviderRequest.ask(pid, req, state.provider_ms[key])

  def base_opts(state), do: [core: state.core, session_id: state.id, cwd: state.cwd]

  def tool_context(state, %Turn{} = turn) do
    effective = turn.tool_modes || turn.modes
    work = turn.work_limits

    %{
      session_id: state.id,
      permission_mode: effective.permission_mode,
      interaction_mode: effective.interaction_mode,
      max_output_tokens: min_limit(state.init.max_output_tokens, work && work.max_output_tokens),
      providers: intersect_providers(state.init.limits.providers, work && work.providers),
      tools_restricted?: state.registry.only != nil or (work != nil and is_list(work.tools)),
      turn_tools: work && work.tools,
      grants: MapSet.to_list(turn.grants),
      model: Helyx.ModelRef.to_string(turn.model),
      provider_opts: state.init.provider_opts,
      model_context: state.plugins.model_context
    }
  end

  defp min_limit(nil, b), do: b
  defp min_limit(a, nil), do: a
  defp min_limit(a, b), do: min(a, b)

  defp intersect_providers(nil, b), do: b
  defp intersect_providers(a, nil), do: a
  defp intersect_providers(a, b), do: Enum.filter(a, &(&1 in b))

  def modes(state), do: Map.take(state.init, [:permission_mode, :interaction_mode, :effort])

  @spec turn_specs(t(), Turn.t()) :: [Helyx.Tool.spec()]
  def turn_specs(%__MODULE__{registry: %{specs: specs}}, %Turn{
        work_limits: %Limits{tools: allowed}
      })
      when is_list(allowed),
      do: Enum.filter(specs, &(&1.name in allowed))

  def turn_specs(%__MODULE__{registry: %{specs: specs}}, _turn), do: specs

  @spec live_env(t(), Turn.t() | nil) :: Limits.live_env()
  def live_env(%__MODULE__{} = state, turn \\ nil) do
    {turn_modes, model, provider} =
      case turn do
        %Turn{modes: turn_modes, model: model, provider: provider} ->
          {turn_modes, model, provider}

        nil ->
          {modes(state), state.model, state.provider}
      end

    %{
      tools:
        if(state.registry.only != nil, do: Enum.map(state.registry.specs, & &1.name), else: nil),
      sources?: state.registry.sources != [] or map_size(state.sources) > 0,
      permission_mode: turn_modes.permission_mode,
      interaction_mode: turn_modes.interaction_mode,
      max_output_tokens: state.init.max_output_tokens,
      provider_id: model.provider,
      native_tools?: Input.native_tools?(state.core, provider)
    }
  end

  def disable_plugins(plugins, disabled) do
    Map.new(plugins, fn {key, mod} ->
      {key, if(mod != nil and MapSet.member?(disabled, mod), do: nil, else: mod)}
    end)
  end

  # Core options come first so user provider_opts cannot shadow them.
  def init_opts(state, model, resume_id, resume_usage, turn_modes \\ nil) do
    %{provider_opts: provider_opts, max_output_tokens: limit} = state.init

    [
      provider_id: model.provider,
      resume_id: resume_id,
      resume_usage: resume_usage,
      max_output_tokens: limit
    ] ++ Map.to_list(turn_modes || modes(state)) ++ base_opts(state) ++ provider_opts
  end
end
