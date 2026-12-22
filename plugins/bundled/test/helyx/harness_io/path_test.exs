defmodule Helyx.HarnessIO.PathTest do
  # Global PATH lookup for harness programs and perl; must stay async: false.
  use ExUnit.Case, async: false

  import Helyx.Test.OSHelpers

  alias Helyx.Provider.{ClaudeCode, Codex}
  alias Helyx.Test.Hands

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    Hands.fake()
    bin = Path.join(tmp, "bin")
    File.mkdir_p!(bin)
    for program <- ["claude", "codex"], do: write_exe(bin, program)

    found = %{kill: System.find_executable("kill"), sleep: System.find_executable("sleep")}
    path = System.get_env("PATH")
    System.put_env("PATH", bin)
    on_exit(fn -> System.put_env("PATH", path) end)
    %{bin: bin, work: tmp, found: found}
  end

  defp write_exe(bin, name, script \\ "") do
    path = Path.join(bin, name)
    File.write!(path, "#!/bin/sh\n" <> script)
    File.chmod!(path, 0o755)
  end

  test "missing perl on PATH fails claude and codex", %{work: work} do
    for provider <- [ClaudeCode, Codex] do
      assert {:error, reason} = provider.init("m", [], cwd: work)
      assert String.starts_with?(reason, "perl not found"), inspect(provider)
    end
  end

  test "exiting perl cleans UTF-8 and unholds", %{bin: bin, work: work, found: found} do
    # `Helyx.Watchdog.start/4` strips invalid UTF-8; without kill(1) the hold stays.
    write_exe(bin, "perl", "printf 'bad \\351 byte'\nexit 1\n")

    assert Codex.init("m", [], cwd: work) ==
             {:error, {:not_started, "the perl watchdog gave no marker: bad  byte"}}

    assert [{:watchdog, _, _}] = Hands.held()

    # With kill(1) on PATH confirming exit, the failed start drops its hold (#802).
    Hands.fake()
    File.ln_s!(found.kill, Path.join(bin, "kill"))
    write_exe(bin, "perl", "exit 1\n")

    assert Codex.init("m", [], cwd: work) ==
             {:error, {:not_started, "the perl watchdog gave no marker: "}}

    assert Hands.held() == []
  end

  test "watchdog alive past deadline keeps its hold", %{bin: bin, work: work, found: found} do
    # Exceed preamble limit with no marker, then keep running after port close.
    write_exe(bin, "perl", "trap '' PIPE\nprintf '%5000s' x\nexec #{found.sleep} 30\n")
    File.ln_s!(found.kill, Path.join(bin, "kill"))

    assert {:error, {:not_started, "the perl watchdog gave no marker: " <> _}} =
             Codex.init("m", [], cwd: work)

    assert [{:watchdog, group, _record}] = Hands.held()
    assert os_alive?("-#{group}")
    signal_group("KILL", group)
  end
end
