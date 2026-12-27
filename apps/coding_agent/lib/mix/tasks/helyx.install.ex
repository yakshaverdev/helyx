defmodule Mix.Tasks.Helyx.Install do
  @shortdoc "Builds the helyx release and installs it"
  @moduledoc """
  Builds the `helyx` release of the current checkout and installs it under
  `helyx-code-cli` (leaving `helyx` available for the standalone `helyx_cli`
  framework tool, #933).

      mix helyx.install [--prefix DIR] [--bin-dir DIR]

  The build goes to `<prefix>/releases/<commit>` (default prefix
  `~/.helyx`), `<prefix>/current` points at it, and `<bin-dir>/helyx-code-cli`
  (default `~/.local/bin`) starts it. When `<bin-dir>/helyx` is absent or is a
  legacy Code launcher, a thin compatibility wrapper is also kept there so
  existing Helyx Code invocations continue to work; when another tool such as
  `helyx_cli` already owns `<bin-dir>/helyx`, it is left untouched. An existing
  build folder is never replaced, and the install keeps the build that `current`
  pointed at before and every build that a running VM holds. The task runs in
  `prod`. The design is in `docs/features/local-release.md`.
  """

  use Mix.Task

  alias CodingAgent.Lease

  @usage "usage: mix helyx.install [--prefix DIR] [--bin-dir DIR]"

  @impl true
  def run(argv) do
    opts = parse(argv)
    prefix = Path.expand(opts[:prefix] || "~/.helyx")
    releases = Path.join(prefix, "releases")
    File.mkdir_p!(releases)
    build = Path.join(releases, ".build-#{System.pid()}")

    try do
      Mix.Task.run("release", ["helyx", "--path", build, "--quiet"])
      install(build, prefix, Path.expand(opts[:bin_dir] || "~/.local/bin"))
    after
      File.rm_rf!(build)
    end
  end

  @doc false
  @spec install(Path.t(), Path.t(), Path.t(), keyword()) :: :ok
  def install(build, prefix, bin_dir, opts \\ []) do
    releases = Path.join(prefix, "releases")
    current = Path.join(prefix, "current")
    previous = previous(current)

    [_erts, version] =
      build |> Path.join("releases/start_erl.data") |> File.read!() |> String.split()

    [_app_version, commit] = String.split(version, "+", parts: 2)
    name = free_name(releases, commit, 1)
    copy_serve_helper!(build)
    File.rename!(build, Path.join(releases, name))

    # Atomically swap `current` before updating the launcher so `current/bin/helyx_serve`
    # exists before the new launcher points to it; roll back `current` if launcher install fails.
    swap_current!(releases, current, name)

    try do
      write_launcher(current, bin_dir, opts)
    rescue
      error ->
        restore_current(releases, current, previous)
        reraise error, __STACKTRACE__
    end

    Mix.shell().info("installed #{version} in #{Path.join(releases, name)}")

    # Prune old builds after the swap, keeping `previous` and any build leased by a running VM.
    for entry <- File.ls!(releases), entry not in [name, previous] do
      delete(Path.join(releases, entry), entry)
    end

    :ok
  end

  defp swap_current!(releases, current, name) do
    link = Path.join(releases, ".current-#{System.pid()}")
    _ = File.rm(link)
    File.ln_s!(Path.join("releases", name), link)
    File.rename!(link, current)
  end

  defp restore_current(_releases, current, nil), do: _ = File.rm(current)

  defp restore_current(releases, current, previous) do
    swap_current!(releases, current, previous)
  rescue
    _ -> :ok
  end

  defp delete(build, entry) do
    if Lease.held?(build) do
      Mix.shell().info("keeping #{entry}: a VM runs from it")
    else
      with {:error, reason, file} <- File.rm_rf(build) do
        Mix.shell().error("could not delete #{file}: #{:file.format_error(reason)}")
      end
    end
  end

  defp parse(argv) do
    case OptionParser.parse(argv, strict: [prefix: :string, bin_dir: :string]) do
      {opts, [], []} -> opts
      _ -> Mix.raise(@usage)
    end
  rescue
    _ in [ArgumentError, UnicodeConversionError] -> Mix.raise(@usage)
  end

  defp previous(current) do
    case File.read_link(current) do
      {:ok, target} -> Path.basename(target)
      {:error, :enoent} -> nil
    end
  end

  defp free_name(releases, commit, k) do
    name = if k == 1, do: commit, else: "#{commit}-#{k}"

    case File.lstat(Path.join(releases, name)) do
      {:error, :enoent} -> name
      _ -> free_name(releases, commit, k + 1)
    end
  end

  defp copy_serve_helper!(build) do
    src = Application.app_dir(:coding_agent, "priv/helyx_serve")
    dst = Path.join(build, "bin/helyx_serve")
    File.cp!(src, dst)
    File.chmod!(dst, 0o755)
  end

  @code_launcher_name "helyx-code-cli"

  defp write_launcher(current, bin_dir, opts) do
    File.mkdir_p!(bin_dir)
    code_launcher = Path.join(bin_dir, @code_launcher_name)
    tmp = Path.join(bin_dir, ".helyx-install")

    script = Path.join(current, "bin/helyx")
    serve_helper = Path.join(current, "bin/helyx_serve")
    command = "#{sh_quote(script)} eval 'System.halt(CodingAgent.CLI.main(System.argv()))' \"$@\""

    File.write!(tmp, """
    #!/bin/sh
    if [ "$1" = serve ]; then
      exec #{sh_quote(serve_helper)} #{command} </dev/null
    fi
    HELYX_LAUNCHER=#{sh_quote(code_launcher)}
    export HELYX_LAUNCHER
    exec #{command}
    """)

    File.chmod!(tmp, 0o755)
    File.rename!(tmp, code_launcher)

    maybe_write_compat_shim(bin_dir, code_launcher, opts)
  end

  defp maybe_write_compat_shim(bin_dir, code_launcher, opts) do
    compat = Path.join(bin_dir, "helyx")
    external_cli = find_standalone_cli(compat, opts)

    cond do
      is_binary(external_cli) ->
        # A standalone helyx_cli already exists on PATH; never shadow it, and
        # clean up any old Code launcher/shim we owned.
        if legacy_code_file?(compat), do: _ = File.rm(compat)

        Mix.shell().info(
          "helyx is provided by #{external_cli}; Helyx Code launcher installed at #{code_launcher}"
        )

      owns_compat_path?(compat) ->
        tmp = Path.join(bin_dir, ".helyx-compat-install")

        File.write!(tmp, """
        #!/bin/sh
        # Helyx Code compatibility shim (delegates to #{@code_launcher_name})
        if [ "$1" = "new" ] && [ -x "${MIX_HOME:-$HOME/.mix}/escripts/helyx" ]; then
          exec "${MIX_HOME:-$HOME/.mix}/escripts/helyx" "$@"
        fi
        exec #{sh_quote(code_launcher)} "$@"
        """)

        File.chmod!(tmp, 0o755)
        File.rename!(tmp, compat)

      true ->
        Mix.shell().info(
          "keeping existing #{compat} (owned by helyx_cli); Helyx Code launcher installed at #{code_launcher}"
        )
    end
  end

  defp find_standalone_cli(compat_path, opts) do
    expanded_compat = resolve_path(compat_path)
    path_env = Keyword.get_lazy(opts, :path_env, fn -> System.get_env("PATH") || "" end)

    path_env
    |> String.split(":", trim: true)
    |> Enum.map(&Path.expand(Path.join(&1, "helyx")))
    |> Enum.find(fn candidate ->
      resolved = resolve_path(candidate)

      resolved != expanded_compat and executable_regular_file?(resolved) and
        not legacy_code_file?(resolved)
    end)
  end

  defp resolve_path(path) do
    expanded = Path.expand(path)

    case File.read_link(expanded) do
      {:ok, target} -> Path.expand(target, Path.dirname(expanded))
      _ -> expanded
    end
  end

  defp executable_regular_file?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  defp legacy_code_file?(path) do
    with {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         {:ok, content} <- File.read(path) do
      String.contains?(content, "CodingAgent.CLI.main") or
        String.contains?(content, @code_launcher_name)
    else
      _ -> false
    end
  end

  defp owns_compat_path?(path) do
    case File.lstat(path) do
      {:error, :enoent} -> true
      _ -> legacy_code_file?(path)
    end
  end

  defp sh_quote(text), do: "'" <> String.replace(text, "'", ~S('\'')) <> "'"
end
