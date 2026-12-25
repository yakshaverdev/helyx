defmodule Helyx.NativeBuild do
  @moduledoc false
  # Shared incremental C11 build helper for bundled and product Mix compilers.

  import Bitwise

  @base_cflags ~w(-std=c11 -O2 -Wall -Wextra)

  @spec compile([{Path.t(), Path.t()}], keyword()) :: {:ok | :noop, []}
  def compile(targets, opts \\ []) do
    {exe, cc_args} = compiler!()
    flags = cflags(Mix.env())
    force? = Keyword.get(opts, :force?, false)

    built? =
      Enum.reduce(targets, false, fn {src, dst}, acc ->
        stamp = stamp_path(dst)
        digest = fingerprint(src, exe, cc_args, flags)

        if force? or stale?(dst, stamp, digest) do
          compile_one!(src, dst, stamp, exe, cc_args, flags, digest)
          true
        else
          acc
        end
      end)

    if built?, do: {:ok, []}, else: {:noop, []}
  end

  defp stamp_path(dst), do: Path.join(Path.dirname(dst), ".#{Path.basename(dst)}.sha256")

  defp cflags(env) when env in [:dev, :test], do: @base_cflags ++ ["-Werror"]
  defp cflags(_env), do: @base_cflags

  defp fingerprint(src, exe, cc_args, flags) do
    payload = :erlang.term_to_binary({File.read!(src), exe, cc_args, flags})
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

  defp compile_one!(src, dst, stamp, exe, cc_args, flags, digest) do
    priv = Path.dirname(dst)
    File.mkdir_p!(priv)
    name = Path.basename(dst)
    suffix = "#{System.pid()}.#{System.unique_integer([:positive])}"
    tmp = Path.join(priv, ".#{name}.#{suffix}")
    stamp_tmp = Path.join(priv, ".#{name}.sha256.#{suffix}")

    try do
      case System.cmd(exe, cc_args ++ flags ++ ["-o", tmp, src], stderr_to_stdout: true) do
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
                "install a C compiler or set CC to build Helyx native helpers"
            )

          exe ->
            {exe, args}
        end

      [] ->
        Mix.raise("CC environment variable is empty")
    end
  end
end
