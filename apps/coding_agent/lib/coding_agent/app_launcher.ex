defmodule CodingAgent.AppLauncher do
  @moduledoc """
  `helyx --app code` and `helyx code`: opens Helyx Code, the desktop app of
  `clients/rust/app`, on the server of the data folder
  (`docs/features/helyx-code-design.md`, section 5). The binary is the first
  executable of `$HELYX_DESKTOP_BIN`, `~/.helyx/bin/helyx-desktop`,
  `clients/rust/target/release/helyx-desktop` and
  `clients/rust/target/debug/helyx-desktop` of the source tree, and
  `helyx-desktop` on the `PATH`. The app gets the data folder as its one
  argument and runs in the given directory.
  """

  import Bitwise

  @apps ["code"]
  @binary "helyx-desktop"
  @root Path.expand("../../../..", __DIR__)
  @hint "no #{@binary} found; build it with: cd clients/rust && cargo build --release -p #{@binary}"

  # Detach the app into its own session (or a nohup child without `setsid`) so it outlives `helyx`.
  @detach ~S"""
  log=$1
  shift
  if command -v setsid >/dev/null 2>&1; then
    setsid "$@" </dev/null >>"$log" 2>&1 &
  else
    nohup "$@" </dev/null >>"$log" 2>&1 &
  fi
  """

  @typedoc "Runs its argument with `:ok` once the server of the data folder runs."
  @type server :: ((:ok -> term()) -> term())

  @doc """
  Opens the app `app` for the data folder `dir` in the directory `cwd`. Finds
  the binary first, then calls `server` to make sure that a server runs, and
  spawns the app in its callback. With `wait: true` the app runs in the
  foreground until it exits, for a server that lives in this VM; otherwise it
  is detached and its output goes to `<dir>/desktop.log`. An unknown app
  prints one line on stderr and returns 2. `:env` and `:root` replace the OS
  environment and the root of the source tree in tests.
  """
  @spec run(String.t(), Path.t(), Path.t(), server(), keyword()) ::
          :ok | 2 | {:error, String.t()}
  def run(app, dir, cwd, server, opts \\ [])

  def run(app, dir, cwd, server, opts) when app in @apps do
    env = Keyword.get(opts, :env, System.get_env())

    case resolve(env, Keyword.get(opts, :root, @root)) do
      {:ok, bin} -> server.(fn :ok -> open(bin, dir, cwd, opts[:wait] == true) end)
      :error -> {:error, @hint}
    end
  end

  def run(app, _dir, _cwd, _server, _opts) do
    IO.puts(:stderr, "helyx: unknown app #{inspect(app)}; the apps are #{Enum.join(@apps, ", ")}")
    2
  end

  @doc "The first executable `helyx-desktop` for the environment `env` and source tree `root`."
  @spec resolve(%{String.t() => String.t()}, Path.t()) :: {:ok, Path.t()} | :error
  def resolve(env, root) do
    home = if env["HOME"], do: [Path.join([env["HOME"], ".helyx", "bin", @binary])], else: []
    target = Path.join([root, "clients", "rust", "target"])

    path =
      for dir <- String.split(env["PATH"] || "", ":", trim: true), do: Path.join(dir, @binary)

    ([env["HELYX_DESKTOP_BIN"]] ++
       home ++
       [Path.join([target, "release", @binary]), Path.join([target, "debug", @binary])] ++ path)
    |> Enum.find(&executable?/1)
    |> case do
      nil -> :error
      bin -> {:ok, bin}
    end
  end

  defp executable?(path) when path in [nil, ""], do: false

  defp executable?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> (mode &&& 0o111) != 0
      _ -> false
    end
  end

  defp open(bin, dir, cwd, true) do
    case System.cmd(bin, [dir], cd: cwd, into: IO.stream(), stderr_to_stdout: true) do
      {_out, 0} -> :ok
      {_out, status} -> {:error, "#{@binary} exited with status #{status}"}
    end
  end

  defp open(bin, dir, cwd, false) do
    log = Path.join(dir, "desktop.log")

    case System.cmd("/bin/sh", ["-c", @detach, "helyx", log, bin, dir],
           cd: cwd,
           stderr_to_stdout: true
         ) do
      {_out, 0} -> :ok
      {out, _status} -> {:error, "could not start #{@binary}: " <> String.trim(out)}
    end
  end
end
