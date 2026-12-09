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
  @term_tries 20

  # Perl signal supervisor for `helyx serve`: isolates the VM in its own process group so terminal
  # SIGINT hits only Perl, translates termination signals into repeated SIGTERMs (the BEAM drops
  # SIGTERM before its handler boots), and avoids single quotes because it is embedded in `'...'`.
  @serve """
  use Config; use POSIX (); use Time::HiRes (); my $stop = 0;
  my %skip = map { $_ => 1 } qw(ZERO KILL STOP CHLD CLD CONT TSTP TTIN TTOU URG WINCH INFO NUM32 NUM33
    ILL TRAP ABRT IOT BUS FPE SEGV SYS EMT);
  @skip{qw(IO POLL)} = (1, 1) if $^O eq "darwin";
  my $count = sub { $stop++ };
  for my $name (split " ", $Config{sig_name}) {
    $SIG{$name} = $count unless $skip{$name} or ($SIG{$name} // "") eq "IGNORE";
  }
  my $pid = fork;
  defined $pid or die "helyx: fork: $!\\n";
  if (!$pid) {
    setpgrp(0, 0);
    exec { $ARGV[0] } @ARGV or die "helyx: $ARGV[0]: $!\\n";
  }
  my ($sent, $ticks, $next) = (0, 0, 0);
  while (1) {
    if (waitpid($pid, POSIX::WNOHANG()) == $pid) {
      exit(POSIX::WIFEXITED($?) ? POSIX::WEXITSTATUS($?) : 128 + POSIX::WTERMSIG($?));
    }
    my $now = Time::HiRes::time();
    if ($stop > $sent) {
      ($sent, $next) = ($stop, $now + 1);
      kill "TERM", $pid;
    } elsif ($stop && $ticks < #{@term_tries} && $now >= $next) {
      ($ticks, $next) = ($ticks + 1, $now + 1);
      kill "TERM", $pid;
    }
    Time::HiRes::sleep(0.25);
  }
  """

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
    File.rename!(build, Path.join(releases, name))
    write_launcher(Path.join(current, "bin/helyx"), bin_dir)

    # Atomically swap `current` via rename so concurrent starts see either the old or new build.
    link = Path.join(releases, ".current-#{System.pid()}")
    _ = File.rm(link)
    File.ln_s!(Path.join("releases", name), link)
    File.rename!(link, current)
    Mix.shell().info("installed #{version} in #{Path.join(releases, name)}")

    # Prune old builds after the swap, keeping `previous` and any build leased by a running VM.
    for entry <- File.ls!(releases), entry not in [name, previous] do
      delete(Path.join(releases, entry), entry)
    end

    :ok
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

  defp write_launcher(script, bin_dir) do
    File.mkdir_p!(bin_dir)
    launcher = Path.join(bin_dir, "helyx")
    tmp = Path.join(bin_dir, ".helyx-install")

    command = "#{sh_quote(script)} eval 'System.halt(CodingAgent.CLI.main(System.argv()))' \"$@\""

    File.write!(tmp, """
    #!/bin/sh
    if [ "$1" = serve ]; then
      exec perl -e '#{@serve}' -- #{command} </dev/null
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
