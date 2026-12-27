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
    code_root = Keyword.get(opts, :code_root, List.to_string(:code.root_dir()))
    release_root = get_env.("RELEASE_ROOT")

    get_env.("__BURRITO") not in [nil, ""] and
      not mix_loaded? and
      is_binary(release_root) and release_root != "" and
      Path.expand(release_root) == Path.expand(code_root)
  end
end
