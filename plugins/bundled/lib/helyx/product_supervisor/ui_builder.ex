defmodule Helyx.ProductSupervisor.UiBuilder do
  @moduledoc false
  # Zero-Node Desktop UI bundler for `Helyx.ProductSupervisor`.
  #
  # Compiles a product's `clients/desktop/index.{tsx,ts}` into a single CommonJS
  # bundle (plus optional sibling CSS) using the native `esbuild` binary executed
  # under `Helyx.Watchdog`. React and `@helyx/desktop-shell/*` are kept external
  # so the prebuilt `Helyx.app` supplies its own React instance and host table.

  alias Helyx.ProtectedPath
  alias Helyx.Watchdog

  @default_timeout_ms 30_000
  @max_bundle_bytes 4 * 1024 * 1024
  @max_output_bytes 16_384
  @entry_candidates ["clients/desktop/index.tsx", "clients/desktop/index.ts"]
  @externals [
    "react",
    "react/jsx-runtime",
    "react-dom",
    "@helyx/desktop-shell/*"
  ]

  @type bundle :: %{
          sha: String.t(),
          js: binary(),
          css: binary(),
          entry: String.t()
        }

  @spec default_timeout_ms() :: pos_integer()
  def default_timeout_ms, do: @default_timeout_ms

  @spec max_bundle_bytes() :: pos_integer()
  def max_bundle_bytes, do: @max_bundle_bytes

  @doc "Allocates a unique staging directory path under `build_dir` (or system tmp)."
  @spec new_stage_dir(Path.t() | nil) :: Path.t()
  def new_stage_dir(build_dir) do
    base = build_dir || System.tmp_dir!()
    rand = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    Path.join(base, "ui_stage_#{rand}")
  end

  @doc "Finds `clients/desktop/index.tsx` or `.ts` strictly inside `project_dir`."
  @spec find_entry(Path.t() | nil) :: {:ok, Path.t(), String.t()} | :none
  def find_entry(nil), do: :none
  def find_entry(""), do: :none

  def find_entry(project_dir) when is_binary(project_dir) do
    root = Path.expand(project_dir)

    Enum.find_value(@entry_candidates, :none, fn rel ->
      candidate = Path.expand(rel, root)

      if File.regular?(candidate) and inside_dir?(candidate, root) do
        {:ok, candidate, rel}
      end
    end)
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

  @doc "Bundles the product's Desktop entrypoint into `{sha, js, css, entry}`, or `:none`."
  @spec build(map()) :: :none | {:ok, bundle()} | {:error, term()}
  def build(%{project_dir: project_dir} = cfg) do
    case find_entry(project_dir) do
      :none ->
        :none

      {:ok, entry_path, rel_entry} ->
        esbuild_opt = Map.get(cfg, :esbuild, :auto)
        install? = Map.get(cfg, :install_esbuild, true)
        timeout_ms = Map.get(cfg, :ui_timeout_ms, @default_timeout_ms)

        with {:ok, exe} <-
               resolve_esbuild(esbuild_opt, install?: install?, timeout_ms: timeout_ms) do
          run_esbuild(exe, project_dir, entry_path, rel_entry, cfg, timeout_ms)
        end
    end
  end

  defp run_esbuild(exe, project_dir, entry_path, rel_entry, cfg, timeout_ms) do
    stage_dir = Map.get(cfg, :stage_dir) || new_stage_dir(Map.get(cfg, :build_dir))
    out_js = Path.join(stage_dir, "bundle.js")
    out_css = Path.join(stage_dir, "bundle.css")

    case File.mkdir_p(stage_dir) do
      :ok ->
        try do
          argv = build_argv(exe, entry_path, out_js)

          case Watchdog.run(argv, project_dir, timeout_ms,
                 hold: false,
                 keep: {:tail, @max_output_bytes}
               ) do
            {:ok, _output, 0} ->
              read_bundle_outputs(out_js, out_css, rel_entry)

            {:ok, output, status} ->
              {:error, {:ui_build_failed, status, String.trim(output)}}

            {:timeout, output} ->
              {:error, {:ui_build_timeout, String.trim(output)}}

            {:error, reason} ->
              {:error, {:ui_build_failed, reason}}
          end
        after
          _ = File.rm_rf(stage_dir)
        end

      {:error, reason} ->
        {:error, {:ui_build_failed, reason}}
    end
  end

  defp build_argv(exe, entry_path, out_js) do
    externals = Enum.map(@externals, &("--external:" <> &1))

    [
      exe,
      entry_path,
      "--bundle",
      "--format=cjs",
      "--jsx=automatic",
      "--target=safari16",
      "--tsconfig-raw={}",
      "--loader:.svg=dataurl",
      "--loader:.png=dataurl",
      "--loader:.woff2=dataurl",
      "--outfile=" <> out_js
      | externals
    ]
  end

  defp read_bundle_outputs(out_js, out_css, rel_entry) do
    with {:ok, js} <- read_bounded(out_js, @max_bundle_bytes),
         {:ok, css} <- read_optional_bounded(out_css, @max_bundle_bytes - byte_size(js)) do
      sha =
        :crypto.hash(:sha256, js <> <<0>> <> css)
        |> Base.encode16(case: :lower)

      {:ok, %{sha: sha, js: js, css: css, entry: rel_entry}}
    end
  end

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

  # Use `self()` as lock requester ID so concurrent callers serialize cleanly,
  # and never mutate global `:esbuild` Application env (Esbuild.install/0 already
  # defaults to configured_version/latest_version and bin_path).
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
