defmodule Mix.Tasks.Compile.HelyxWatchdog do
  @moduledoc false
  # Compiles `c_src/helyx_watchdog.c` into `priv/helyx_watchdog` for `Helyx.Watchdog`.

  use Mix.Task.Compiler

  @impl Mix.Task.Compiler
  def run(args) do
    root = File.cwd!()

    targets = [
      {Path.join(root, "c_src/helyx_watchdog.c"), Path.join(root, "priv/helyx_watchdog")}
    ]

    Helyx.NativeBuild.compile(targets, force?: "--force" in args)
  end

  # `Mix.Tasks.Clean` deletes project `.beam` files (including `Helyx.NativeBuild`)
  # before calling later compilers' `clean/0`, so cleanup must stay self-contained.
  @impl Mix.Task.Compiler
  def clean do
    priv = Path.join(File.cwd!(), "priv")

    for name <- ["helyx_watchdog", ".helyx_watchdog.sha256"] do
      path = Path.join(priv, name)

      case File.rm(path) do
        :ok -> :ok
        {:error, :enoent} -> :ok
        {:error, reason} -> Mix.raise("failed to remove #{path}: #{:file.format_error(reason)}")
      end
    end

    :ok
  end
end
