defmodule Mix.Tasks.Compile.HelyxWatchdog do
  @moduledoc false
  # Compiles bundled C helpers (`helyx_watchdog`, `helyx_quickjs`) into `priv/`,
  # or installs matching prebuilt binaries from `HELYX_PREBUILT_WATCHDOG` /
  # `HELYX_PREBUILT_QUICKJS` (verified against `<prebuilt>.src.sha256`) so
  # machines without a C compiler work seamlessly.

  use Mix.Task.Compiler

  import Bitwise

  @watchdog_prebuilt_env "HELYX_PREBUILT_WATCHDOG"
  @quickjs_prebuilt_env "HELYX_PREBUILT_QUICKJS"

  @impl Mix.Task.Compiler
  def run(args) do
    compile_in(File.cwd!(),
      force?: "--force" in args,
      prebuilt: System.get_env(@watchdog_prebuilt_env),
      prebuilt_quickjs: System.get_env(@quickjs_prebuilt_env)
    )
  end

  @doc false
  @spec compile_in(Path.t(), keyword()) :: {:ok | :noop, []}
  def compile_in(root, opts \\ []) do
    force? = Keyword.get(opts, :force?, false)
    fallback = Keyword.get(opts, :fallback, &Helyx.NativeBuild.compile/2)

    {prebuilt_built?, to_compile} =
      root
      |> native_entries(opts)
      |> Enum.reduce({false, []}, &resolve_entry(&1, &2, force?))

    finish_compile(Enum.reverse(to_compile), prebuilt_built?, fallback, force?)
  end

  defp native_entries(root, opts) do
    qjs_dir = Path.join(root, "c_src/quickjs")
    qjs_h = Path.join(qjs_dir, "quickjs.h")
    qjs_c = Path.join(qjs_dir, "quickjs-amalgam.c")

    watchdog_src = Path.join(root, "c_src/helyx_watchdog.c")
    watchdog_dst = Path.join(root, "priv/helyx_watchdog")

    quickjs_src = Path.join(root, "c_src/helyx_quickjs.c")
    quickjs_dst = Path.join(root, "priv/helyx_quickjs")

    [
      %{
        prebuilt: Keyword.get(opts, :prebuilt),
        sources: [watchdog_src],
        dst: watchdog_dst,
        target: {watchdog_src, watchdog_dst}
      },
      %{
        prebuilt: Keyword.get(opts, :prebuilt_quickjs),
        sources: [quickjs_src, qjs_h, qjs_c],
        dst: quickjs_dst,
        target: %{
          src: quickjs_src,
          dst: quickjs_dst,
          deps: [qjs_h],
          ldflags: ["-lm", "-lpthread"],
          objects: [
            %{
              src: qjs_c,
              deps: [qjs_h],
              cflags: ~w(-std=c11 -O1 -D_GNU_SOURCE -Wno-unused-parameter -Wno-sign-compare),
              cache?: true
            }
          ]
        }
      }
    ]
  end

  defp resolve_entry(entry, {built?, compile_acc}, force?) do
    case install_prebuilt(entry.prebuilt, entry.sources, entry.dst, force?) do
      {:ok, :ok} -> {true, compile_acc}
      {:ok, :noop} -> {built?, compile_acc}
      :fallback -> {built?, [entry.target | compile_acc]}
    end
  end

  defp finish_compile([], true, _fallback, _force?), do: {:ok, []}
  defp finish_compile([], false, _fallback, _force?), do: {:noop, []}

  defp finish_compile(targets, prebuilt_built?, fallback, force?) do
    case fallback.(targets, force?: force?) do
      {:ok, diagnostics} -> {:ok, diagnostics}
      {:noop, diagnostics} -> {if(prebuilt_built?, do: :ok, else: :noop), diagnostics}
    end
  end

  # `Mix.Tasks.Clean` deletes project `.beam` files (including `Helyx.NativeBuild`)
  # before calling later compilers' `clean/0`, so cleanup must stay self-contained.
  @impl Mix.Task.Compiler
  def clean do
    priv = Path.join(File.cwd!(), "priv")

    for name <- [
          "helyx_watchdog",
          ".helyx_watchdog.sha256",
          "helyx_quickjs",
          ".helyx_quickjs.sha256"
        ] do
      path = Path.join(priv, name)

      case File.rm(path) do
        :ok -> :ok
        {:error, :enoent} -> :ok
        {:error, reason} -> Mix.raise("failed to remove #{path}: #{:file.format_error(reason)}")
      end
    end

    _ = File.rm_rf(Path.join(priv, ".obj_cache"))
    :ok
  end

  @doc false
  @spec source_digest([Path.t()]) :: {:ok, String.t()} | {:error, File.posix()}
  def source_digest([single]) do
    with {:ok, bytes} <- File.read(single), do: {:ok, sha256_hex(bytes)}
  end

  def source_digest(paths) when is_list(paths) and paths != [] do
    paths
    |> Enum.reduce_while({:ok, []}, fn path, {:ok, acc} ->
      case File.read(path) do
        {:ok, bytes} -> {:cont, {:ok, [sha256_hex(bytes) <> "\n" | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, parts} -> {:ok, parts |> Enum.reverse() |> IO.iodata_to_binary() |> sha256_hex()}
      error -> error
    end
  end

  defp install_prebuilt(prebuilt, sources, dst, force?) do
    with prebuilt when is_binary(prebuilt) and prebuilt != "" <- prebuilt,
         true <- executable?(prebuilt),
         {:ok, src_sha} <- source_digest(sources),
         {:ok, expected_src_sha} <- File.read(prebuilt <> ".src.sha256"),
         true <- String.downcase(String.trim(expected_src_sha)) == src_sha,
         {:ok, bin_bytes} <- File.read(prebuilt) do
      base = Path.basename(dst)
      stamp = Path.join(Path.dirname(dst), ".#{base}.sha256")
      digest = "prebuilt:" <> src_sha <> ":" <> sha256_hex(bin_bytes)

      if not force? and executable?(dst) and File.read(stamp) == {:ok, digest} do
        {:ok, :noop}
      else
        write_prebuilt!(dst, stamp, base, bin_bytes, digest)
        {:ok, :ok}
      end
    else
      _ -> :fallback
    end
  end

  defp write_prebuilt!(dst, stamp, base, bin_bytes, digest) do
    priv = Path.dirname(dst)
    File.mkdir_p!(priv)
    suffix = "#{System.pid()}.#{System.unique_integer([:positive])}"
    tmp = Path.join(priv, ".#{base}.#{suffix}")
    stamp_tmp = Path.join(priv, ".#{base}.sha256.#{suffix}")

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
