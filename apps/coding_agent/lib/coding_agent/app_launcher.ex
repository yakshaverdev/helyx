defmodule CodingAgent.AppLauncher do
  @moduledoc """
  `helyx --app code` and `helyx code`: opens Helyx Code, the Tauri desktop app
  of `clients/desktop` (ADR 0017), on the server of the data folder
  (`docs/features/helyx-code-design.md`, section 5). The binary is the first
  executable `helyx-code` or `helyx-desktop` of `$HELYX_DESKTOP_BIN`,
  `/Applications/Helyx Code.app/Contents/MacOS/helyx-code`,
  `/Applications/Helyx.app/Contents/MacOS/helyx-desktop`,
  `~/.helyx/bin/`, `clients/desktop/src-tauri/target/release` and
  `target/debug` of the source tree, and the `PATH`.

  The app gets the data folder as its one argument and as `HELYX_DATA_DIR`,
  the directory as `HELYX_INITIAL_CWD`, and runs in that directory, so its New
  Thread stage opens on the folder of `helyx code [dir]`.
  """

  import Bitwise

  @apps ["code"]
  @binaries ["helyx-code", "helyx-desktop"]
  @bundles ["Helyx Code.app/Contents/MacOS/helyx-code", "Helyx.app/Contents/MacOS/helyx-desktop"]
  @applications "/Applications"
  @root Path.expand("../../../..", __DIR__)
  @hint "no helyx-code or helyx-desktop found; build Helyx Code with: " <>
          "cd clients/desktop && npm install && " <>
          "HELYX_ENTRY=../../apps/coding_agent/clients/desktop/main.tsx npm run tauri build"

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
  prints one line on stderr and returns 2. `:env`, `:root`, and
  `:applications` replace the OS environment, the root of the source tree,
  and the `/Applications` folder in tests.
  """
  @spec run(String.t(), Path.t(), Path.t(), server(), keyword()) ::
          :ok | 2 | {:error, String.t()}
  def run(app, dir, cwd, server, opts \\ [])

  def run(app, dir, cwd, server, opts) when app in @apps do
    env = Keyword.get(opts, :env, System.get_env())
    root = Keyword.get(opts, :root, @root)

    case resolve(env, root, Keyword.get(opts, :applications, @applications)) do
      {:ok, bin} -> server.(fn :ok -> open(bin, dir, cwd, opts[:wait] == true) end)
      :error -> {:error, @hint}
    end
  end

  def run(app, _dir, _cwd, _server, _opts) do
    IO.puts(:stderr, "helyx: unknown app #{inspect(app)}; the apps are #{Enum.join(@apps, ", ")}")
    2
  end

  @doc """
  The first executable `helyx-code` binary for the environment `env`, the
  source tree `root`, and the applications folder `applications`.
  """
  @spec resolve(%{String.t() => String.t()}, Path.t(), Path.t()) :: {:ok, Path.t()} | :error
  def resolve(env, root, applications \\ @applications) do
    tauri = Path.join([root, "clients", "desktop", "src-tauri", "target"])

    ([env["HELYX_DESKTOP_BIN"]] ++
       Enum.map(@bundles, &Path.join(applications, &1)) ++
       candidates(env, tauri))
    |> Enum.find(&executable?/1)
    |> case do
      nil -> :error
      bin -> {:ok, bin}
    end
  end

  # `~/.helyx/bin`, the release and debug builds of `target`, and the `PATH`.
  defp candidates(env, target) do
    home =
      if env["HOME"],
        do: Enum.map(@binaries, &Path.join([env["HOME"], ".helyx", "bin", &1])),
        else: []

    built =
      for dir <- ["release", "debug"], bin <- @binaries, do: Path.join([target, dir, bin])

    path =
      for dir <- String.split(env["PATH"] || "", ":", trim: true),
          bin <- @binaries,
          do: Path.join(dir, bin)

    home ++ built ++ path
  end

  defp executable?(path) when path in [nil, ""], do: false

  defp executable?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> (mode &&& 0o111) != 0
      _ -> false
    end
  end

  defp open(bin, dir, cwd, true) do
    case System.cmd(bin, [dir],
           cd: cwd,
           env: app_env(dir, cwd),
           into: IO.stream(),
           stderr_to_stdout: true
         ) do
      {_out, 0} -> :ok
      {_out, status} -> {:error, "#{Path.basename(bin)} exited with status #{status}"}
    end
  end

  defp open(bin, dir, cwd, false) do
    log = Path.join(dir, "desktop.log")

    case System.cmd("/bin/sh", ["-c", @detach, "helyx", log, bin, dir],
           cd: cwd,
           env: app_env(dir, cwd),
           stderr_to_stdout: true
         ) do
      {_out, 0} -> :ok
      {out, _status} -> {:error, "could not start #{Path.basename(bin)}: " <> String.trim(out)}
    end
  end

  defp app_env(dir, cwd), do: [{"HELYX_DATA_DIR", dir}, {"HELYX_INITIAL_CWD", cwd}]
end
