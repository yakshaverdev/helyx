defmodule Mix.Tasks.Helyx.Import do
  @moduledoc """
  Import version 1 files with `mix helyx.import SESSIONS_DIR`.
  Stop the server and back up the directory first. Each file is one
  transaction. Existing ids and source files are left intact.
  """
  use Mix.Task
  @shortdoc "Import legacy JSONL sessions into helyx.db"

  @impl true
  def run([dir]) do
    unless File.dir?(dir), do: Mix.raise("Expected a sessions directory")
    Mix.Task.run("app.start")
    {:ok, store} = Helyx.Store.start_link(dir: dir)

    try do
      errors =
        dir
        |> Path.join("*/*.jsonl")
        |> Path.wildcard(match_dot: true)
        |> Enum.count(fn file ->
          case Helyx.Store.import_jsonl(store, file) do
            :ok ->
              Mix.shell().info("Imported #{file}")
              false

            {:error, {:create_failed, :eexist}} ->
              Mix.shell().info("Already present #{file}")
              false

            {:error, reason} ->
              Mix.shell().error("Skipped #{file} (#{inspect(reason)})")
              true
          end
        end)

      if errors > 0, do: Mix.raise("#{errors} files could not be imported")
    after
      GenServer.stop(store)
    end
  end

  def run(_args), do: Mix.raise("Usage: mix helyx.import SESSIONS_DIR")
end
