defmodule Helyx.Tool.MCP.Launch do
  @moduledoc false

  @keep ~w(HOME LOGNAME PATH SHELL TERM USER TMPDIR LANG)
  @end_wait_ms 1_000

  def start(config, cwd, deadline, opts) do
    argv = ["/bin/sh", "-c", ~S(exec "$0" "$@" 2>/dev/null), config.command | config.args]
    # Strip inherited node env outside `@keep` so host secrets don't leak into MCP servers.
    unset = for {name, _value} <- System.get_env(), name not in @keep, do: name
    unset = Enum.reject(unset, &Map.has_key?(config.env, &1))
    exe = for {:watchdog_exe, exe} <- opts, do: {:watchdog_exe, exe}
    start_opts = [env: Map.to_list(config.env), unset: unset, deadline: deadline] ++ exe
    Helyx.Watchdog.start(argv, cwd, :open, start_opts)
  end

  def shutdown(port) do
    Helyx.Watchdog.write(port, <<0>>)

    receive do
      {^port, {:exit_status, _status}} -> :ok
    after
      @end_wait_ms -> :ok
    end
  end
end
