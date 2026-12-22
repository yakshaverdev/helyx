defmodule Helyx.Session.Server.Flow do
  @moduledoc false

  defmodule Connecting do
    @moduledoc false
    @enforce_keys [:start, :model, :turn]
    defstruct [:pid, :start, :model, :turn, :resumed, :modes, :last_work, close_on_idle: false]

    @type t :: %__MODULE__{}
  end

  defmodule Up do
    @moduledoc false
    @enforce_keys [:pid, :start, :model, :turn]
    defstruct [:pid, :start, :model, :turn, :resumed, :modes, :last_work, close_on_idle: false]

    @type t :: %__MODULE__{}
  end

  defmodule Dying do
    @moduledoc false
    defstruct [:pid, :start, :model, :turn, :resumed, :modes, :last_work, close_on_idle: false]

    @type t :: %__MODULE__{}
  end

  defmodule Idle do
    @moduledoc false
    defstruct provider: :none

    @type t :: %__MODULE__{}
  end

  defmodule Preparing do
    @moduledoc false
    @enforce_keys [:turn, :provider]
    defstruct [:turn, :provider]

    @type t :: %__MODULE__{}
  end

  defmodule Sending do
    @moduledoc false
    @enforce_keys [:turn, :provider]
    defstruct [:turn, :provider, :pending]

    @type t :: %__MODULE__{}
  end

  defmodule Live do
    @moduledoc false
    @enforce_keys [:turn, :provider]
    defstruct [:turn, :provider, :pending]

    @type t :: %__MODULE__{}
  end

  defmodule Waiting do
    @moduledoc false
    @enforce_keys [:wait]
    defstruct [:wait, provider: :none]

    @type t :: %__MODULE__{}
  end

  @type provider :: :none | Connecting.t() | Up.t() | Dying.t()
  @type t :: Idle.t() | Preparing.t() | Sending.t() | Live.t() | Waiting.t()

  defguard is_turn(phase)
           when is_struct(phase, Preparing) or is_struct(phase, Sending) or
                  is_struct(phase, Live)

  @spec idle?(t()) :: boolean()
  def idle?(%Idle{}), do: true
  def idle?(_phase), do: false

  @spec up(Connecting.t()) :: Up.t()
  def up(%Connecting{} = connecting), do: copy(Up, connecting)

  @spec dying(Connecting.t() | Up.t() | Dying.t()) :: Dying.t()
  def dying(%{start: _} = provider), do: copy(Dying, provider)

  @spec no_provider(Idle.t() | Waiting.t()) :: Idle.t() | Waiting.t()
  def no_provider(%{provider: _provider} = phase), do: %{phase | provider: :none}

  defp copy(module, provider) do
    struct(module, %{
      pid: provider.pid,
      start: provider.start,
      model: provider.model,
      turn: provider.turn,
      resumed: provider.resumed,
      modes: provider.modes,
      last_work: provider.last_work,
      close_on_idle: provider.close_on_idle
    })
  end
end
