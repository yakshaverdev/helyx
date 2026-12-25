defmodule Mix.Tasks.Compile.CodingAgentNative do
  @moduledoc false
  # Compiles `c_src/helyx_lock.c` and `c_src/helyx_serve.c` into `_build/.../priv/`.

  use Mix.Task.Compiler

  @targets [
    {"c_src/helyx_lock.c", "helyx_lock"},
    {"c_src/helyx_serve.c", "helyx_serve"}
  ]

  @impl Mix.Task.Compiler
  def run(args) do
    root = File.cwd!()
    priv = Path.join(Mix.Project.app_path(), "priv")
    targets = for {src, name} <- @targets, do: {Path.join(root, src), Path.join(priv, name)}
    Helyx.NativeBuild.compile(targets, force?: "--force" in args)
  end

  # Keep `clean/0` independent of `Helyx.NativeBuild` so `mix clean` never relies on
  # beam availability after earlier compiler clean steps.
  @impl Mix.Task.Compiler
  def clean do
    priv = Path.join(Mix.Project.app_path(), "priv")

    for {_src, name} <- @targets, file <- [name, ".#{name}.sha256"] do
      path = Path.join(priv, file)

      case File.rm(path) do
        :ok -> :ok
        {:error, :enoent} -> :ok
        {:error, reason} -> Mix.raise("failed to remove #{path}: #{:file.format_error(reason)}")
      end
    end

    :ok
  end
end
