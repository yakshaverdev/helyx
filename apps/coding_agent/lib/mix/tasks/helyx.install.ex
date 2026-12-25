defmodule Mix.Tasks.Helyx.Install do
  @shortdoc "Builds the helyx release and installs it"
  @moduledoc """
  Builds the `helyx` release of the current checkout and installs it, so
  that `helyx` starts the coding agent in any folder.

      mix helyx.install [--prefix DIR] [--bin-dir DIR]

  The build goes to `<prefix>/releases/<commit>` (default prefix
  `~/.helyx`), `<prefix>/current` points at it, and `<bin-dir>/helyx`
  (default `~/.local/bin`) starts it. An existing build folder is never
  replaced, and the install keeps the build that `current` pointed at before
  and every build that a running VM holds. The task runs in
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
  @spec install(Path.t(), Path.t(), Path.t()) :: :ok
  def install(build, prefix, bin_dir) do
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
      write_launcher(current, bin_dir)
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

  defp write_launcher(current, bin_dir) do
    File.mkdir_p!(bin_dir)
    launcher = Path.join(bin_dir, "helyx")
    tmp = Path.join(bin_dir, ".helyx-install")

    script = Path.join(current, "bin/helyx")
    serve_helper = Path.join(current, "bin/helyx_serve")
    command = "#{sh_quote(script)} eval 'System.halt(CodingAgent.CLI.main(System.argv()))' \"$@\""

    File.write!(tmp, """
    #!/bin/sh
    if [ "$1" = serve ]; then
      exec #{sh_quote(serve_helper)} #{command} </dev/null
    fi
    HELYX_LAUNCHER=#{sh_quote(launcher)}
    export HELYX_LAUNCHER
    exec #{command}
    """)

    File.chmod!(tmp, 0o755)
    File.rename!(tmp, launcher)
  end

  defp sh_quote(text), do: "'" <> String.replace(text, "'", ~S('\'')) <> "'"
end
