defmodule Mix.Tasks.Compile.CodingAgentNative do
  @moduledoc false
  # Compiles `c_src/helyx_lock.c` and `c_src/helyx_serve.c` into `_build/.../priv/`.

  use Mix.Task.Compiler

  import Bitwise

  @targets [
    {"c_src/helyx_lock.c", "helyx_lock"},
    {"c_src/helyx_serve.c", "helyx_serve"}
  ]
  @base_cflags ~w(-std=c11 -O2 -Wall -Wextra)

  @impl Mix.Task.Compiler
  def run(args) do
    root = File.cwd!()
    priv = Path.join(Mix.Project.app_path(), "priv")
    {exe, cc_args} = compiler!()
    flags = cflags()
    force? = "--force" in args

    built? =
      Enum.reduce(@targets, false, fn {rel_src, name}, acc ->
        src = Path.join(root, rel_src)
        dst = Path.join(priv, name)
        stamp = Path.join(priv, ".#{name}.sha256")
        digest = fingerprint(src, exe, cc_args, flags)

        if force? or stale?(dst, stamp, digest) do
          compile!(src, dst, stamp, exe, cc_args, flags, digest)
          true
        else
          acc
        end
      end)

    if built?, do: {:ok, []}, else: {:noop, []}
  end

  @impl Mix.Task.Compiler
  def clean do
    priv = Path.join(Mix.Project.app_path(), "priv")

    for {_src, name} <- @targets, rel <- [name, ".#{name}.sha256"] do
      rm_f!(Path.join(priv, rel))
    end

    :ok
  end

  defp rm_f!(path) do
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> Mix.raise("failed to remove #{path}: #{:file.format_error(reason)}")
    end
  end

  defp cflags do
    if Mix.env() in [:dev, :test], do: @base_cflags ++ ["-Werror"], else: @base_cflags
  end

  defp fingerprint(src, exe, cc_args, flags) do
    source = File.read!(src)
    payload = :erlang.term_to_binary({source, exe, cc_args, flags})
    Base.encode16(:crypto.hash(:sha256, payload), case: :lower)
  end

  defp stale?(dst, stamp, digest) do
    not executable?(dst) or File.read(stamp) != {:ok, digest}
  end

  defp executable?(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, mode: mode}} -> band(mode, 0o111) != 0
      _other -> false
    end
  end

  defp compile!(src, dst, stamp, exe, cc_args, flags, digest) do
    priv = Path.dirname(dst)
    File.mkdir_p!(priv)
    name = Path.basename(dst)
    suffix = "#{System.pid()}.#{System.unique_integer([:positive])}"
    tmp = Path.join(priv, ".#{name}.#{suffix}")
    stamp_tmp = Path.join(priv, ".#{name}.sha256.#{suffix}")

    try do
      args = cc_args ++ flags ++ ["-o", tmp, src]

      case System.cmd(exe, args, stderr_to_stdout: true) do
        {_, 0} ->
          File.chmod!(tmp, 0o755)
          File.rename!(tmp, dst)
          File.write!(stamp_tmp, digest)
          File.rename!(stamp_tmp, stamp)

        {output, status} ->
          Mix.raise(
            "failed to compile #{src} with #{exe} (exit #{status}):\n#{String.trim(output)}"
          )
      end
    after
      _ = File.rm(tmp)
      _ = File.rm(stamp_tmp)
    end
  end

  defp compiler! do
    raw = System.get_env("CC") || "cc"

    case OptionParser.split(raw) do
      [cmd | args] ->
        case System.find_executable(cmd) do
          nil ->
            Mix.raise(
              "C compiler #{inspect(cmd)} not found on PATH; " <>
                "install a C compiler or set CC to build coding_agent native helpers"
            )

          exe ->
            {exe, args}
        end

      [] ->
        Mix.raise("CC environment variable is empty")
    end
  end
end
