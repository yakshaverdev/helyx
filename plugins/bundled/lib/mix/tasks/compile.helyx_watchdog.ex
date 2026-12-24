defmodule Mix.Tasks.Compile.HelyxWatchdog do
  @moduledoc false
  # Compiles `c_src/helyx_watchdog.c` into `priv/helyx_watchdog` for `Helyx.Watchdog`.

  use Mix.Task.Compiler

  import Bitwise

  @source "c_src/helyx_watchdog.c"
  @target "priv/helyx_watchdog"
  @stamp "priv/.helyx_watchdog.sha256"
  @base_cflags ~w(-std=c11 -O2 -Wall -Wextra)

  @impl Mix.Task.Compiler
  def run(args) do
    root = File.cwd!()
    src = Path.join(root, @source)
    dst = Path.join(root, @target)
    stamp = Path.join(root, @stamp)
    {exe, cc_args} = compiler!()
    flags = cflags()
    digest = fingerprint(src, exe, cc_args, flags)

    if "--force" in args or stale?(dst, stamp, digest) do
      compile!(src, dst, stamp, exe, cc_args, flags, digest)
      {:ok, []}
    else
      {:noop, []}
    end
  end

  @impl Mix.Task.Compiler
  def clean do
    root = File.cwd!()
    for rel <- [@target, @stamp], do: rm_f!(Path.join(root, rel))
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
    suffix = "#{System.pid()}.#{System.unique_integer([:positive])}"
    tmp = Path.join(priv, ".helyx_watchdog.#{suffix}")
    stamp_tmp = Path.join(priv, ".helyx_watchdog.sha256.#{suffix}")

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
            "failed to compile #{@source} with #{exe} (exit #{status}):\n#{String.trim(output)}"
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
                "install a C compiler or set CC to build #{@target}"
            )

          exe ->
            {exe, args}
        end

      [] ->
        Mix.raise("CC environment variable is empty")
    end
  end
end
