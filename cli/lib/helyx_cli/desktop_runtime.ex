defmodule HelyxCLI.DesktopRuntime do
  @moduledoc false
  # Resolves, downloads (with SHA-256 verification), caches, and locates the
  # prebuilt bare Helyx Desktop shell (`Helyx.app` on macOS, `helyx-desktop` on
  # Linux) for `helyx dev`.

  alias HelyxCLI.{Catalog, ReleaseArchive}

  @type os_kind :: :macos | :linux
  @type target :: %{triple: String.t(), kind: os_kind()}
  @type resolved :: %{executable: Path.t(), kind: os_kind(), tag: String.t() | :custom}

  @doc "Detects the host OS/architecture triple for prebuilt Helyx Desktop releases."
  @spec target_triple(keyword()) :: {:ok, target()} | {:error, String.t()}
  def target_triple(opts \\ []) do
    os_type = Keyword.get_lazy(opts, :os_type, &:os.type/0)

    arch =
      Keyword.get_lazy(opts, :arch, fn ->
        :erlang.system_info(:system_architecture)
        |> List.to_string()
        |> String.split("-")
        |> hd()
      end)

    case {os_type, arch} do
      {{:unix, :darwin}, a} when a in ["aarch64", "arm64", "arm"] ->
        {:ok, %{triple: "aarch64-apple-darwin", kind: :macos}}

      {{:unix, :darwin}, a} when a in ["x86_64", "amd64"] ->
        {:ok, %{triple: "x86_64-apple-darwin", kind: :macos}}

      {{:unix, :linux}, a} when a in ["x86_64", "amd64"] ->
        {:ok, %{triple: "x86_64-unknown-linux-gnu", kind: :linux}}

      {os, a} ->
        {:error,
         "prebuilt Helyx Desktop is not available for #{inspect(os)}/#{a} yet; run `helyx dev --no-desktop` or pass `--desktop-app <path>`"}
    end
  end

  @doc "Ensures a matching Helyx Desktop binary is available locally, downloading if needed."
  @spec ensure_installed(keyword()) :: {:ok, resolved()} | {:error, String.t()}
  def ensure_installed(opts \\ []) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)

    override =
      Keyword.get(opts, :desktop_app) ||
        ReleaseArchive.blank_to_nil(get_env.("HELYX_DESKTOP_APP"))

    if is_binary(override) do
      resolve_override(override, opts)
    else
      with {:ok, target} <- target_triple(opts),
           {:ok, tags} <- resolve_candidate_tags(opts, get_env) do
        resolve_or_download(target, tags, opts, get_env)
      end
    end
  end

  @doc "Parses a `DESKTOP-SHA256SUMS.txt` file and returns the expected 64-hex SHA for `filename`."
  @spec parse_checksum(String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def parse_checksum(content, filename),
    do: ReleaseArchive.parse_checksum(content, filename, "DESKTOP-SHA256SUMS.txt")

  @doc "Computes the lowercase hex SHA-256 digest of a file in streaming chunks."
  @spec sha256_file(Path.t()) :: {:ok, String.t()} | {:error, String.t()}
  def sha256_file(path), do: ReleaseArchive.sha256_file(path)

  @doc "Validates `tar -tzf` entry paths against absolute paths, traversal, and unexpected prefixes."
  @spec validate_tar_entries([String.t()], String.t()) :: :ok | {:error, String.t()}
  def validate_tar_entries(entries, expected_root),
    do: ReleaseArchive.validate_tar_entries(entries, expected_root)

  @doc false
  @spec parse_curl_http_code(String.t()) :: String.t() | nil
  def parse_curl_http_code(output), do: ReleaseArchive.parse_curl_http_code(output)

  @doc false
  @spec sweep_stale_stages(Path.t()) :: :ok
  def sweep_stale_stages(cache_root), do: ReleaseArchive.sweep_stale_stages(cache_root)

  # Internal helpers

  defp resolve_override(path, opts) do
    expanded = Path.expand(path)
    os_type = Keyword.get_lazy(opts, :os_type, &:os.type/0)
    kind = if os_type == {:unix, :darwin}, do: :macos, else: :linux

    cond do
      String.ends_with?(expanded, ".app") and File.dir?(expanded) ->
        bin = Path.join([expanded, "Contents", "MacOS", "helyx-desktop"])

        if ReleaseArchive.executable_file?(bin),
          do: {:ok, %{executable: bin, kind: :macos, tag: :custom}},
          else: {:error, "Desktop app bundle #{expanded} is missing executable #{bin}"}

      ReleaseArchive.executable_file?(expanded) ->
        {:ok, %{executable: expanded, kind: kind, tag: :custom}}

      true ->
        {:error, "Desktop binary not found or not executable: #{expanded}"}
    end
  end

  defp resolve_candidate_tags(opts, get_env) do
    explicit =
      Keyword.get(opts, :desktop_tag) ||
        ReleaseArchive.blank_to_nil(get_env.("HELYX_DESKTOP_TAG"))

    case explicit do
      nil ->
        ver = Catalog.generator_version()
        {:ok, ["v#{ver}", "desktop-v#{ver}"]}

      tag ->
        if ReleaseArchive.valid_tag?(tag),
          do: {:ok, [tag]},
          else: {:error, "invalid Desktop release tag #{inspect(tag)}"}
    end
  end

  defp resolve_or_download(target, tags, opts, get_env) do
    cache_root = cache_root(opts, get_env)
    ReleaseArchive.sweep_stale_stages(cache_root)

    case find_cached(cache_root, target, tags) do
      {:ok, resolved} -> {:ok, resolved}
      :miss -> download_first_available(cache_root, target, tags, opts, get_env)
    end
  end

  defp find_cached(cache_root, target, tags) do
    Enum.find_value(tags, :miss, fn tag ->
      dest_dir = Path.join(cache_root, tag)
      bin = binary_inside(dest_dir, target.kind)

      if ReleaseArchive.safe_dest_path?(cache_root, dest_dir) and
           ReleaseArchive.safe_entry_inside?(dest_dir, bin, :executable) do
        {:ok, %{executable: bin, kind: target.kind, tag: tag}}
      end
    end)
  end

  defp download_first_available(cache_root, target, [tag | rest], opts, get_env) do
    spec = %{
      label: "Helyx Desktop #{tag} (#{target.triple})",
      sums_filename: "DESKTOP-SHA256SUMS.txt",
      archive_name: "helyx-desktop-#{tag}-#{target.triple}.tar.gz",
      expected_root: "helyx-desktop-#{tag}-#{target.triple}",
      tag: tag,
      base_url: ReleaseArchive.resolve_base_url("HELYX_DESKTOP_URL_BASE", opts, get_env),
      cache_root: cache_root,
      dest_dir: Path.join(cache_root, tag),
      valid_extracted?: fn root ->
        ReleaseArchive.safe_entry_inside?(root, binary_inside(root, target.kind), :executable)
      end,
      check_symlinks?: false,
      max_time_s: 300
    }

    case ReleaseArchive.download_and_install(spec, opts) do
      {:ok, dest_dir} ->
        {:ok, %{executable: binary_inside(dest_dir, target.kind), kind: target.kind, tag: tag}}

      {:error, :not_found, _msg} when rest != [] ->
        download_first_available(cache_root, target, rest, opts, get_env)

      {:error, _kind, msg} ->
        {:error, msg}
    end
  end

  defp cache_root(opts, get_env) do
    case Keyword.get(opts, :cache_dir) do
      dir when is_binary(dir) and dir != "" ->
        Path.expand(dir)

      _ ->
        home = get_env.("HOME") || System.user_home!()
        Path.join([home, ".helyx", "desktop"])
    end
  end

  defp binary_inside(dir, :macos),
    do: Path.join([dir, "Helyx.app", "Contents", "MacOS", "helyx-desktop"])

  defp binary_inside(dir, :linux), do: Path.join(dir, "helyx-desktop")
end
