defmodule Helyx.SearchTest do
  use ExUnit.Case, async: true

  import Helyx.Test.OSHelpers

  alias Helyx.Search

  @moduletag :tmp_dir

  defp fake_rg(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
    path
  end

  test "timeout kills the rg subprocess and its process group cleanly", %{tmp_dir: dir} do
    pid_file = Path.join(dir, "rg.pid")

    rg =
      fake_rg(dir, "hang-rg", """
      echo $$ > '#{pid_file}'
      sleep 30 &
      exec sleep 30
      """)

    args = %{"pattern" => "hit", "ignore_case" => false, "context" => 0, "limit" => 10}

    assert {:error, "search timed out after 500 ms"} =
             Search.grep(args, dir, rg: rg, deadline_ms: 500)

    group = wait_for_pid(pid_file)
    assert group_gone_within?(group)
  end

  test "preserves exit codes 0, 1, and 2 through the watchdog", %{tmp_dir: dir} do
    args = %{"pattern" => "hit", "ignore_case" => false, "context" => 0, "limit" => 10}

    ok_rg = fake_rg(dir, "ok-rg", "printf 'a.txt:1:hit\\nb.txt:2:hit\\n'\nexit 0\n")
    assert {:ok, "a.txt:1:hit\nb.txt:2:hit"} = Search.grep(args, dir, rg: ok_rg)

    miss_rg = fake_rg(dir, "miss-rg", "exit 1\n")
    assert {:ok, "no match"} = Search.grep(args, dir, rg: miss_rg)

    err_rg = fake_rg(dir, "err-rg", "echo 'regex parse error' >&2\nexit 2\n")
    assert {:error, "regex parse error"} = Search.grep(args, dir, rg: err_rg)
  end
end
