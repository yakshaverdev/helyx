defmodule Helyx.Tool.Bash.PreambleTest do
  # Unknown locale makes perl write a startup warning before the watchdog marker.
  # Not async: locale and PATH env vars are VM-global.
  use ExUnit.Case, async: false

  import Helyx.Test.OSHelpers

  alias Helyx.Tool.Bash

  @moduletag :tmp_dir

  setup do
    put_env("LC_ALL", "xx_NOPE.UTF-8")
    Helyx.Test.Hands.fake(self())
  end

  defp put_env(name, value) do
    old = System.get_env(name)
    System.put_env(name, value)
    on_exit(fn -> if old, do: System.put_env(name, old), else: System.delete_env(name) end)
  end

  defp bash(cmd, dir), do: Bash.run(%{"command" => cmd}, dir)

  test "finds markers after perl warnings rejects forged env and reports early perl exit",
       %{tmp_dir: dir} do
    assert {:ok, text} = bash("ps -o pgid= -p $$", dir)
    assert_received {:held, {:command, group, _record}}
    # Marker line is stripped; only the command's own pgid matches the held marker.
    assert [[pgid]] = Regex.scan(~r/^\s*(\d+)\s*$/m, text, capture: :all_but_first)
    assert pgid == Integer.to_string(group)

    assert {:error, err} = bash("pwd", Path.join(dir, "gone"))
    assert err =~ "did not start"

    # A line from the environment cannot pass for a marker.
    put_env("LC_ALL", "xx\n4242\n0\nyy")
    assert {:error, forged_err} = bash("pwd", Path.join(dir, "gone"))
    assert forged_err =~ "cannot enter"
    assert {:ok, ok_text} = bash("echo ran", dir)
    assert ok_text =~ "ran\n"

    # A perl that exits before the watchdog runs is a start error, not its exit code.
    bin = dir |> Path.join("bin") |> tap(&File.mkdir_p!/1)
    perl = Path.join(bin, "perl")
    File.write!(perl, "#!/bin/sh\necho NopeNope\nexit 3\n")
    File.chmod!(perl, 0o755)
    put_env("PATH", bin <> ":" <> System.get_env("PATH"))
    assert {:error, exit_err} = bash("pwd", dir)
    assert exit_err =~ "did not start" and exit_err =~ "NopeNope"
  end

  test "bounds overlong warnings without running leaking processes or exposing env",
       %{tmp_dir: dir} do
    # perl prints every locale value; >4 KiB closes with no marker and reaps child.
    put_env("LC_MESSAGES", String.duplicate("x", 5000))
    assert {:error, _} = bash("sleep 30", dir)
    assert_received {:held, {:watchdog, watchdog, _record}}
    assert gone_within?("-#{watchdog}")

    ran = Path.join(dir, "ran")

    for cwd <- [dir, Path.join(dir, "gone")] do
      assert {:error, text} = bash("touch #{ran}", cwd)
      assert text =~ "did not start"
    end

    refute File.exists?(ran)

    for value <- [String.duplicate("\n", 5000), String.duplicate("x", 60_000)] do
      put_env("LC_MESSAGES", value)
      # Bind boolean before assert so failure output never leaks huge env values.
      {:error, text} = bash("true", dir)
      named? = String.starts_with?(text, "the command did not start: the perl watchdog")
      assert named?, "the error does not start with the perl watchdog"
    end
  end
end
