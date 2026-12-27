defmodule HelyxCLI.Application do
  @moduledoc false

  use Application

  alias HelyxCLI.CLI

  @impl true
  def start(_type, _args) do
    if standalone_burrito?() do
      _ = :logger.set_primary_config(:level, :none)
      argv = :init.get_plain_arguments() |> Enum.map(&List.to_string/1)
      CLI.main(argv)
    else
      Supervisor.start_link([], strategy: :one_for_one, name: HelyxCLI.Supervisor)
    end
  end

  @doc false
  @spec standalone_burrito?(keyword()) :: boolean()
  def standalone_burrito?(opts \\ []) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)
    mix_loaded? = Keyword.get(opts, :mix_loaded?, Code.ensure_loaded?(Mix))
    escript? = Keyword.get(opts, :escript?, running_as_escript?())

    get_env.("__BURRITO") not in [nil, ""] and not mix_loaded? and not escript?
  end

  # Note: `:escript.script_name/0` simply returns `hd(:init.get_plain_arguments())`,
  # so it must NOT be used to detect escript execution. Actual escripts boot via
  # `-run escript start ...`.
  @doc false
  @spec running_as_escript?() :: boolean()
  def running_as_escript? do
    case :init.get_argument(:run) do
      {:ok, runs} -> Enum.any?(runs, &match?([~c"escript" | _], &1))
      _ -> false
    end
  end
end
