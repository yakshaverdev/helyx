defmodule Mix.Tasks.Helyx do
  @shortdoc "Runs the coding agent CLI (`serve`, `code`, `pair`, `-p`, `--list`)"
  @moduledoc """
  Runs the coding agent CLI from the source tree (`CodingAgent.CLI`).
  `mix helyx --help` prints the commands, options, and exit statuses.
  Sessions are written under `~/.helyx/sessions`. A bad argument or a failed
  start prints one line on stderr and stops Mix with status 1. With `-p`,
  print mode (`CodingAgent.Print`) halts the VM with its status itself.
  """

  use Mix.Task

  @impl true
  def run(argv) do
    Mix.Task.run("app.config")

    case CodingAgent.CLI.main(argv) do
      0 -> :ok
      status -> exit({:shutdown, status})
    end
  end
end
