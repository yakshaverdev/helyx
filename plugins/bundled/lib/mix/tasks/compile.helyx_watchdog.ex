defmodule Mix.Tasks.Compile.HelyxWatchdog do
  @moduledoc false
  # Compiles `c_src/helyx_watchdog.c` into `priv/helyx_watchdog` for `Helyx.Watchdog`,
  # or installs a matching prebuilt binary from `HELYX_PREBUILT_WATCHDOG` (verified
  # against `<prebuilt>.src.sha256`) so machines without a C compiler work seamlessly.

  use Mix.Task.Compiler

  import Bitwise

  @prebuilt_env "HELYX_PREBUILT_WATCHDOG"

  @impl Mix.Task.Compiler
  def run(args) do
    compile_in(File.cwd!(),
      force?: "--force" in args,
      prebuilt: System.get_env(@prebuilt_env)
    )
  end

  @doc false
  @spec compile_in(Path.t(), keyword()) :: {:ok | :noop, []}
  def compile_in(root, opts \\ []) do
    src = Path.join(root, "c_src/helyx_watchdog.c")
    dst = Path.join(root, "priv/helyx_watchdog")
    force? = Keyword.get(opts, :force?, false)
    prebuilt = Keyword.get(opts, :prebuilt)
    fallback = Keyword.get(opts, :fallback, &Helyx.NativeBuild.compile/2)

    case install_prebuilt(prebuilt, src, dst, force?) do
      {:ok, status} -> {status, []}
      :fallback -> fallback.([{src, dst}], force?: force?)
    end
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

  defp install_prebuilt(prebuilt, src, dst, force?) do
    with prebuilt when is_binary(prebuilt) and prebuilt != "" <- prebuilt,
         true <- executable?(prebuilt),
         {:ok, src_bytes} <- File.read(src),
         src_sha = sha256_hex(src_bytes),
         {:ok, expected_src_sha} <- File.read(prebuilt <> ".src.sha256"),
         true <- String.downcase(String.trim(expected_src_sha)) == src_sha,
         {:ok, bin_bytes} <- File.read(prebuilt) do
      stamp = Path.join(Path.dirname(dst), ".helyx_watchdog.sha256")
      digest = "prebuilt:" <> src_sha <> ":" <> sha256_hex(bin_bytes)

      if not force? and executable?(dst) and File.read(stamp) == {:ok, digest} do
        {:ok, :noop}
      else
        write_prebuilt!(dst, stamp, bin_bytes, digest)
        {:ok, :ok}
      end
    else
      _ -> :fallback
    end
  end

  defp write_prebuilt!(dst, stamp, bin_bytes, digest) do
    priv = Path.dirname(dst)
    File.mkdir_p!(priv)
    suffix = "#{System.pid()}.#{System.unique_integer([:positive])}"
    tmp = Path.join(priv, ".helyx_watchdog.#{suffix}")
    stamp_tmp = Path.join(priv, ".helyx_watchdog.sha256.#{suffix}")

    try do
      File.write!(tmp, bin_bytes)
      File.chmod!(tmp, 0o755)
      File.rename!(tmp, dst)
      File.write!(stamp_tmp, digest)
      File.rename!(stamp_tmp, stamp)
    after
      _ = File.rm(tmp)
      _ = File.rm(stamp_tmp)
    end
  end

  defp executable?(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, mode: mode}} -> band(mode, 0o111) != 0
      _other -> false
    end
  end

  defp sha256_hex(bytes) do
    :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
  end
end
