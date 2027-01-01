defmodule Helyx.NativeBuild do
  @moduledoc false
  # Shared incremental C11 build helper for bundled and product Mix compilers.

  import Bitwise

  @base_cflags ~w(-std=c11 -O2 -Wall -Wextra)

  @type target ::
          {Path.t(), Path.t()}
          | %{
              required(:src) => Path.t(),
              required(:dst) => Path.t(),
              optional(:cflags) => [String.t()],
              optional(:ldflags) => [String.t()],
              optional(:deps) => [Path.t()],
              optional(:objects) => [
                %{
                  required(:src) => Path.t(),
                  optional(:cflags) => [String.t()],
                  optional(:deps) => [Path.t()],
                  optional(:cache?) => boolean()
                }
              ]
            }

  @spec compile([target()], keyword()) :: {:ok | :noop, []}
  def compile(targets, opts \\ []) do
    {exe, cc_args} = compiler!()
    cc_id = compiler_identity(exe, cc_args)
    default_flags = cflags(Mix.env())
    force? = Keyword.get(opts, :force?, false)

    built? =
      Enum.reduce(targets, false, fn target, acc ->
        spec = normalize_target(target, default_flags)
        stamp = stamp_path(spec.dst)
        digest = target_fingerprint(spec, exe, cc_args, cc_id)

        if force? or stale?(spec.dst, stamp, digest) do
          compile_target!(spec, stamp, exe, cc_args, cc_id, digest, force?)
          true
        else
          acc
        end
      end)

    if built?, do: {:ok, []}, else: {:noop, []}
  end

  defp normalize_target({src, dst}, default_flags) do
    %{src: src, dst: dst, cflags: default_flags, ldflags: [], deps: [], objects: []}
  end

  defp normalize_target(%{} = map, default_flags) do
    %{
      src: Map.fetch!(map, :src),
      dst: Map.fetch!(map, :dst),
      cflags: Map.get(map, :cflags, default_flags),
      ldflags: Map.get(map, :ldflags, []),
      deps: Map.get(map, :deps, []),
      objects: Map.get(map, :objects, [])
    }
  end

  defp stamp_path(dst), do: Path.join(Path.dirname(dst), ".#{Path.basename(dst)}.sha256")

  defp cflags(env) when env in [:dev, :test], do: @base_cflags ++ ["-Werror"]
  defp cflags(_env), do: @base_cflags

  defp target_fingerprint(spec, exe, cc_args, cc_id) do
    obj_hashes =
      Enum.map(spec.objects, fn obj ->
        object_fingerprint(obj, exe, cc_args, cc_id)
      end)

    payload =
      :erlang.term_to_binary(
        {hash_files([spec.src | spec.deps]), exe, cc_args, cc_id, spec.cflags, spec.ldflags,
         obj_hashes}
      )

    Base.encode16(:crypto.hash(:sha256, payload), case: :lower)
  end

  defp object_fingerprint(obj, exe, cc_args, cc_id) do
    flags = Map.get(obj, :cflags, @base_cflags)
    deps = Map.get(obj, :deps, [])
    payload = :erlang.term_to_binary({hash_files([obj.src | deps]), exe, cc_args, cc_id, flags})
    Base.encode16(:crypto.hash(:sha256, payload), case: :lower)
  end

  defp compiler_identity(exe, cc_args) do
    machine = probe_compiler(exe, cc_args ++ ["-dumpmachine"])
    version = exe |> probe_compiler(cc_args ++ ["--version"]) |> first_line()
    {machine, version}
  end

  defp probe_compiler(exe, args) do
    case System.cmd(exe, args, stderr_to_stdout: true) do
      {out, 0} -> String.trim(out)
      _other -> ""
    end
  end

  defp first_line(text), do: text |> String.split("\n", parts: 2) |> hd() |> String.trim()

  defp hash_files(paths) do
    Enum.map(paths, fn path -> :crypto.hash(:sha256, File.read!(path)) end)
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

  defp compile_target!(spec, stamp, exe, cc_args, cc_id, digest, force?) do
    priv = Path.dirname(spec.dst)
    File.mkdir_p!(priv)
    obj_paths = Enum.map(spec.objects, &ensure_object!(&1, priv, exe, cc_args, cc_id, force?))

    name = Path.basename(spec.dst)
    suffix = "#{System.pid()}.#{System.unique_integer([:positive])}"
    tmp = Path.join(priv, ".#{name}.#{suffix}")
    stamp_tmp = Path.join(priv, ".#{name}.sha256.#{suffix}")

    args = cc_args ++ spec.cflags ++ ["-o", tmp, spec.src] ++ obj_paths ++ spec.ldflags

    try do
      case System.cmd(exe, args, stderr_to_stdout: true) do
        {_, 0} ->
          File.chmod!(tmp, 0o755)
          File.rename!(tmp, spec.dst)
          File.write!(stamp_tmp, digest)
          File.rename!(stamp_tmp, stamp)

        {output, status} ->
          Mix.raise(
            "failed to compile #{spec.src} with #{exe} (exit #{status}):\n#{String.trim(output)}"
          )
      end
    after
      _ = File.rm(tmp)
      _ = File.rm(stamp_tmp)
    end
  end

  defp ensure_object!(obj, priv, exe, cc_args, cc_id, force?) do
    flags = Map.get(obj, :cflags, @base_cflags)
    digest = object_fingerprint(obj, exe, cc_args, cc_id)
    dir = if Map.get(obj, :cache?, false), do: object_cache_dir(priv), else: priv
    File.mkdir_p!(dir)
    dst = Path.join(dir, "#{Path.basename(obj.src, ".c")}-#{binary_part(digest, 0, 16)}.o")

    if not force? and File.regular?(dst) do
      dst
    else
      suffix = "#{System.pid()}.#{System.unique_integer([:positive])}"
      tmp = "#{dst}.#{suffix}.tmp"

      try do
        case System.cmd(exe, cc_args ++ flags ++ ["-c", "-o", tmp, obj.src],
               stderr_to_stdout: true
             ) do
          {_, 0} ->
            File.rename!(tmp, dst)
            dst

          {output, status} ->
            Mix.raise(
              "failed to compile #{obj.src} with #{exe} (exit #{status}):\n#{String.trim(output)}"
            )
        end
      after
        _ = File.rm(tmp)
      end
    end
  end

  defp object_cache_dir(fallback) do
    base =
      case System.get_env("XDG_CACHE_HOME") do
        path when is_binary(path) and path != "" ->
          Path.join(path, "helyx/native")

        _other ->
          case System.user_home() do
            home when is_binary(home) and home != "" -> Path.join(home, ".cache/helyx/native")
            _ -> Path.join(fallback, ".obj_cache")
          end
      end

    case File.mkdir_p(base) do
      :ok -> base
      {:error, _} -> Path.join(fallback, ".obj_cache")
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
