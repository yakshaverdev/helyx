defmodule Helyx.Tool.Bash.VMKillTest do
  # The whole-VM kill: `kill -9` of the BEAM leaves no process inside the VM
  # to clean up, so only the watchdog can end the command. A second BEAM is
  # booted with this project's code path and runs a command through a real
  # session; the second boot takes seconds, so this file is not async.
  use ExUnit.Case, async: false

  @moduletag :integration

  import Helyx.Test.OSHelpers

  @moduletag timeout: 120_000

  @tag :tmp_dir
  test "kill -9 of the BEAM ends running commands and stdout-holding grandchildren after leader exit",
       %{tmp_dir: dir} do
    running_pidfile = Path.join(dir, "running_pid")
    leader_pidfile = Path.join(dir, "leader_pid")
    grandchild_pidfile = Path.join(dir, "grandchild_pid")

    script = """
    {:ok, _} =
      Helyx.Core.start_link(name: VMKillCore, plugins: [Helyx.Provider.Fake, Helyx.Tool.Bash])

    running = %Helyx.Message.ToolCall{
      id: "r",
      name: "bash",
      arguments: %{"command" => "echo $$ > #{running_pidfile}; exec sleep 60"}
    }

    # Leader exits immediately while background grandchild holds stdout open;
    # the watchdog must keep watching the BEAM port until stdout drains.
    grandchild = %Helyx.Message.ToolCall{
      id: "g",
      name: "bash",
      arguments: %{
        "command" =>
          "sleep 60 & echo $! > #{grandchild_pidfile}; echo $$ > #{leader_pidfile}; exit 0"
      }
    }

    :ok = Helyx.Provider.Fake.script(VMKillCore, "m1", [[running], ["done"]])
    :ok = Helyx.Provider.Fake.script(VMKillCore, "m2", [[grandchild], ["done"]])
    {:ok, s1} = Helyx.Session.start(VMKillCore, model: "fake/m1", cwd: #{inspect(dir)})
    {:ok, s2} = Helyx.Session.start(VMKillCore, model: "fake/m2", cwd: #{inspect(dir)})
    :ok = Helyx.Session.prompt(s1, "go")
    :ok = Helyx.Session.prompt(s2, "go")
    Process.sleep(120_000)
    """

    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:args, paths ++ ["-e", script]}
      ])

    # `elixir` execs into the BEAM, so the port's OS pid is the BEAM's.
    {:os_pid, beam} = Port.info(port, :os_pid)
    running_pid = wait_for_pid(running_pidfile)
    grandchild_pid = wait_for_pid(grandchild_pidfile)
    leader_pid = wait_for_pid(leader_pidfile)

    # Confirm the bash leader has exited (zombie or gone) while its stdout-holding grandchild lives.
    Helyx.Test.Events.wait_until(
      fn ->
        case System.cmd("ps", ["-o", "stat=", "-p", leader_pid], stderr_to_stdout: true) do
          {stat, 0} -> String.starts_with?(String.trim(stat), "Z")
          {_, _} -> true
        end
      end,
      5_000,
      "leader #{leader_pid} did not exit"
    )

    assert os_alive?(grandchild_pid)
    {_, 0} = System.cmd("kill", ["-9", to_string(beam)])
    assert gone_within?(running_pid)
    assert gone_within?(leader_pid)
    assert gone_within?(grandchild_pid)
  end
end
