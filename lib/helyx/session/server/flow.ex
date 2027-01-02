defmodule Helyx.Session.Server.Flow do
  @moduledoc false

  defmodule Provider do
    @moduledoc false
    @enforce_keys [:status, :pid, :model, :turn]
    defstruct [:status, :pid, :model, :turn, :resumed, :modes, :module, :fixed_tools_version]

    @type status :: :connecting | :up | :dying
    @type t :: %__MODULE__{
            status: status(),
            pid: pid(),
            model: Helyx.ModelRef.t(),
            turn: String.t(),
            resumed: String.t() | nil,
            modes: map() | nil,
            module: module() | nil,
            fixed_tools_version: non_neg_integer() | nil
          }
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

  defmodule Suspended do
    @moduledoc false
    @enforce_keys [:suspension, :turn]
    defstruct [:suspension, :turn, provider: :none]

    @type t :: %__MODULE__{
            suspension: Helyx.Session.Suspension.t(),
            turn: Helyx.Session.Turn.t(),
            provider: :none
          }
  end

  @type provider :: :none | Provider.t()
  @type t :: Idle.t() | Preparing.t() | Sending.t() | Live.t() | Waiting.t() | Suspended.t()

  defguard is_turn(phase)
           when is_struct(phase, Preparing) or is_struct(phase, Sending) or
                  is_struct(phase, Live)

  @spec idle?(t()) :: boolean()
  def idle?(%Idle{}), do: true
  def idle?(_phase), do: false

  @spec up(Provider.t()) :: Provider.t()
  def up(%Provider{status: :connecting} = provider), do: %{provider | status: :up}

  @spec dying(Provider.t()) :: Provider.t()
  def dying(%Provider{} = provider), do: %{provider | status: :dying}

  @spec no_provider(Idle.t() | Waiting.t()) :: Idle.t() | Waiting.t()
  def no_provider(%{provider: _provider} = phase), do: %{phase | provider: :none}
end
