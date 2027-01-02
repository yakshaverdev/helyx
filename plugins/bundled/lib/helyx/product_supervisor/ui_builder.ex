defmodule Helyx.ProductSupervisor.UiBuilder do
  @moduledoc false
  # Zero-Node cross-platform Web Surface bundler for `Helyx.ProductSupervisor`.
  #
  # Discovers Web Surface entrypoints under `clients/web/` (`clients/web/index.{tsx,ts,jsx,js}`
  # and `clients/web/<name>/index.{tsx,ts,jsx,js}`) and compiles each into a self-contained
  # browser ESM JS bundle (plus optional sibling CSS) using the native `esbuild` binary
  # executed under `Helyx.Watchdog`.

  alias Helyx.ProtectedPath
  alias Helyx.Watchdog

  @default_timeout_ms 30_000
  @max_bundle_bytes 4 * 1024 * 1024
  @max_output_bytes 16_384
  @max_surfaces 16
  @index_files ["index.tsx", "index.ts", "index.jsx", "index.js"]
  @surface_name_rule ~r/\A[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}\z/

  @type surface_bundle :: %{
          name: String.t(),
          entry: String.t(),
          sha: String.t(),
          js: binary(),
          css: binary()
        }

  @type build_result :: %{
          sha: String.t(),
          surfaces: %{String.t() => surface_bundle()}
        }

  @spec default_timeout_ms() :: pos_integer()
  def default_timeout_ms, do: @default_timeout_ms

  @spec max_bundle_bytes() :: pos_integer()
  def max_bundle_bytes, do: @max_bundle_bytes

  @spec max_surfaces() :: pos_integer()
  def max_surfaces, do: @max_surfaces

  @doc "Allocates a unique staging directory path under `build_dir` (or system tmp)."
  @spec new_stage_dir(Path.t() | nil) :: Path.t()
  def new_stage_dir(build_dir) do
    base = build_dir || System.tmp_dir!()
    rand = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    Path.join(base, "ui_stage_#{rand}")
  end

  @doc """
  Finds Web Surface entrypoints strictly inside `<project_dir>/clients/web/`.

  Discovers the root `clients/web/index.{tsx,ts,jsx,js}` (name `"default"`)
  and any immediate subdirectories `clients/web/<name>/index.{tsx,ts,jsx,js}`
  (name `<name>`), up to #{@max_surfaces} surfaces in sorted order.
  """
  @spec find_entries(Path.t() | nil) :: [{String.t(), Path.t(), String.t()}]
  def find_entries(nil), do: []
  def find_entries(""), do: []

  def find_entries(project_dir) when is_binary(project_dir) do
    root = Path.expand(project_dir)
    web_root = Path.join(root, "clients/web")

    if File.dir?(web_root) and inside_dir?(web_root, root) do
      root_entry = find_index_in(web_root, root, "default", "clients/web")
      sub_entries = find_sub_entries(web_root, root)

      (List.wrap(root_entry) ++ sub_entries)
      |> Enum.take(@max_surfaces)
    else
      []
    end
  end

  @doc "Resolves the `esbuild` executable without requiring Node.js."
  @spec resolve_esbuild(:auto | nil | Path.t(), keyword()) ::
          {:ok, Path.t()} | {:error, :esbuild_unavailable}
  def resolve_esbuild(opt, opts \\ [])

  def resolve_esbuild(nil, _opts), do: {:error, :esbuild_unavailable}

  def resolve_esbuild(path, _opts) when is_binary(path) and path != "" do
    with :ok <- Watchdog.check(),
         true <- File.regular?(path) do
      {:ok, path}
    else
      _ -> {:error, :esbuild_unavailable}
    end
  end

  def resolve_esbuild(:auto, opts) do
    case Watchdog.check() do
      :ok ->
        install? = Keyword.get(opts, :install?, true)
        timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

        find_existing_esbuild() ||
          if(install?, do: install_esbuild(timeout_ms), else: {:error, :esbuild_unavailable})

      _ ->
        {:error, :esbuild_unavailable}
    end
  end

  def resolve_esbuild(_other, _opts), do: {:error, :esbuild_unavailable}

  @doc "Bundles every discovered Web Surface entrypoint into self-contained browser ESM bundles, or `:none`."
  @spec build(map()) :: :none | {:ok, build_result()} | {:error, term()}
  def build(%{project_dir: project_dir} = cfg) do
    case find_entries(project_dir) do
      [] ->
        :none

      entries ->
        esbuild_opt = Map.get(cfg, :esbuild, :auto)
        install? = Map.get(cfg, :install_esbuild, true)
        timeout_ms = Map.get(cfg, :ui_timeout_ms, @default_timeout_ms)

        with {:ok, exe} <-
               resolve_esbuild(esbuild_opt, install?: install?, timeout_ms: timeout_ms) do
          build_all(exe, project_dir, entries, cfg, timeout_ms)
        end
    end
  end

  defp build_all(exe, project_dir, entries, cfg, timeout_ms) do
    stage_dir = Map.get(cfg, :stage_dir) || new_stage_dir(Map.get(cfg, :build_dir))

    case File.mkdir_p(stage_dir) do
      :ok ->
        try do
          compile_entries(exe, project_dir, entries, stage_dir, timeout_ms)
        after
          _ = File.rm_rf(stage_dir)
        end

      {:error, reason} ->
        {:error, {:ui_build_failed, reason}}
    end
  end

  defp compile_entries(exe, project_dir, entries, stage_dir, timeout_ms) do
    Enum.reduce_while(entries, {:ok, %{}}, fn {name, entry_path, rel_entry}, {:ok, acc} ->
      out_dir = Path.join(stage_dir, safe_stage_name(rel_entry))

      case compile_one(exe, project_dir, name, entry_path, rel_entry, out_dir, timeout_ms) do
        {:ok, bundle} -> {:cont, {:ok, Map.put(acc, rel_entry, bundle)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, surfaces} ->
        {:ok, %{sha: aggregate_sha(surfaces), surfaces: surfaces}}

      {:error, _} = err ->
        err
    end
  end

  defp compile_one(exe, project_dir, name, entry_path, rel_entry, out_dir, timeout_ms) do
    out_js = Path.join(out_dir, "bundle.js")
    out_css = Path.join(out_dir, "bundle.css")

    case File.mkdir_p(out_dir) do
      :ok ->
        run_esbuild(exe, project_dir, name, entry_path, rel_entry, out_js, out_css, timeout_ms)

      {:error, reason} ->
        {:error, {:ui_build_failed, reason}}
    end
  end

  defp run_esbuild(exe, project_dir, name, entry_path, rel_entry, out_js, out_css, timeout_ms) do
    argv = build_argv(exe, entry_path, out_js)

    case Watchdog.run(argv, project_dir, timeout_ms,
           hold: false,
           keep: {:tail, @max_output_bytes}
         ) do
      {:ok, _output, 0} ->
        read_bundle_outputs(out_js, out_css, name, rel_entry)

      {:ok, output, status} ->
        {:error, {:ui_build_failed, status, String.trim(output)}}

      {:timeout, output} ->
        {:error, {:ui_build_timeout, String.trim(output)}}

      {:error, reason} ->
        {:error, {:ui_build_failed, reason}}
    end
  end

  defp build_argv(exe, entry_path, out_js) do
    [
      exe,
      entry_path,
      "--bundle",
      "--format=esm",
      "--platform=browser",
      "--jsx=automatic",
      "--target=safari16",
      "--tsconfig-raw={}",
      "--loader:.svg=dataurl",
      "--loader:.png=dataurl",
      "--loader:.woff2=dataurl",
      "--outfile=" <> out_js
    ]
  end

  defp read_bundle_outputs(out_js, out_css, name, rel_entry) do
    with {:ok, js} <- read_bounded(out_js, @max_bundle_bytes),
         {:ok, css} <- read_optional_bounded(out_css, @max_bundle_bytes - byte_size(js)) do
      sha =
        :crypto.hash(:sha256, js <> <<0>> <> css)
        |> Base.encode16(case: :lower)

      {:ok, %{name: name, entry: rel_entry, sha: sha, js: js, css: css}}
    end
  end

  defp aggregate_sha(surfaces) do
    surfaces
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map_join("\n", fn {rel, %{sha: sha}} -> "#{rel}:#{sha}" end)
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp find_sub_entries(web_root, root) do
    case File.ls(web_root) do
      {:ok, names} ->
        names
        |> Enum.sort()
        |> Enum.filter(&Regex.match?(@surface_name_rule, &1))
        |> Enum.flat_map(&find_sub_entry(web_root, root, &1))

      {:error, _} ->
        []
    end
  end

  defp find_sub_entry(web_root, root, name) do
    sub = Path.join(web_root, name)

    if File.dir?(sub) and inside_dir?(sub, root) do
      List.wrap(find_index_in(sub, root, name, Path.join("clients/web", name)))
    else
      []
    end
  end

  defp find_index_in(dir, root, name, rel_prefix) do
    Enum.find_value(@index_files, fn file ->
      candidate = Path.join(dir, file)

      if File.regular?(candidate) and inside_dir?(candidate, root) do
        {name, candidate, Path.join(rel_prefix, file)}
      end
    end)
  end

  defp safe_stage_name(name), do: Base.url_encode64(name, padding: false)

  defp read_bounded(path, max_bytes) when max_bytes >= 0 do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} when size > max_bytes ->
        {:error, :ui_bundle_too_large}

      {:ok, _stat} ->
        case File.read(path) do
          {:ok, bin} when byte_size(bin) <= max_bytes -> {:ok, bin}
          {:ok, _} -> {:error, :ui_bundle_too_large}
          {:error, reason} -> {:error, {:ui_build_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:ui_build_failed, reason}}
    end
  end

  defp read_bounded(_path, _max_bytes), do: {:error, :ui_bundle_too_large}

  defp read_optional_bounded(path, max_bytes) do
    if File.regular?(path), do: read_bounded(path, max_bytes), else: {:ok, ""}
  end

  defp find_existing_esbuild do
    candidates =
      [
        Application.get_env(:esbuild, :path),
        safe_esbuild_bin_path(),
        System.find_executable("esbuild")
      ]
      |> Enum.filter(&(is_binary(&1) and &1 != "" and File.regular?(&1)))

    case candidates do
      [exe | _] -> {:ok, exe}
      [] -> nil
    end
  end

  defp safe_esbuild_bin_path do
    with {:module, mod} <- Code.ensure_loaded(Esbuild),
         true <- function_exported?(mod, :bin_path, 0) do
      mod.bin_path()
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp install_esbuild(timeout_ms) do
    with {:module, mod} <- Code.ensure_loaded(Esbuild),
         true <- function_exported?(mod, :install, 0) do
      install_timeout = min(max(timeout_ms, 1_000), 60_000)
      task = Task.async(fn -> locked_esbuild_install(mod) end)

      case Task.yield(task, install_timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, {:ok, exe}} -> {:ok, exe}
        _ -> {:error, :esbuild_unavailable}
      end
    else
      _ -> {:error, :esbuild_unavailable}
    end
  end

  defp locked_esbuild_install(mod) do
    case :global.trans(
           {{__MODULE__, :install_esbuild}, self()},
           fn -> find_existing_esbuild() || run_esbuild_install(mod) end,
           [node()],
           10
         ) do
      :aborted -> {:error, :esbuild_unavailable}
      result -> result
    end
  end

  defp run_esbuild_install(mod) do
    mod.install()
    find_existing_esbuild() || {:error, :esbuild_unavailable}
  rescue
    _ -> {:error, :esbuild_unavailable}
  catch
    _, _ -> {:error, :esbuild_unavailable}
  end

  defp inside_dir?(path, root) do
    with {:ok, real_root} <- ProtectedPath.realpath(root),
         {:ok, real_path} <- ProtectedPath.realpath(path) do
      prefix = if String.ends_with?(real_root, "/"), do: real_root, else: real_root <> "/"
      String.starts_with?(real_path, prefix)
    else
      _ -> false
    end
  end
end
