defmodule Helyx.HarnessIO.PathTest do
  # Global PATH lookup for harness programs without perl; must stay async: false.
  use ExUnit.Case, async: false

  alias Helyx.HarnessIO
  alias Helyx.Provider.{ClaudeCode, Codex}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    bin = Path.join(tmp, "bin")
    File.mkdir_p!(bin)
    for program <- ["claude", "codex"], do: write_exe(bin, program)

    path = System.get_env("PATH")
    System.put_env("PATH", bin)
    on_exit(fn -> System.put_env("PATH", path) end)
    %{bin: bin, work: tmp}
  end

  defp write_exe(bin, name) do
    path = Path.join(bin, name)
    File.write!(path, "#!/bin/sh\n")
    File.chmod!(path, 0o755)
  end

  test "claude and codex find their programs without perl on PATH and fail when missing",
       %{bin: bin, work: work} do
    assert System.find_executable("perl") == nil
    assert {:ok, _} = HarnessIO.find("claude")
    assert {:ok, _} = HarnessIO.find("codex")

    File.rm!(Path.join(bin, "claude"))
    File.rm!(Path.join(bin, "codex"))

    for {provider, name} <- [{ClaudeCode, "claude"}, {Codex, "codex"}] do
      assert {:error, reason} = provider.init("m", [], cwd: work)
      assert reason == "#{name} not found on PATH"
    end
  end
end
