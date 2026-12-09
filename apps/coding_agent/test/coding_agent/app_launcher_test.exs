defmodule CodingAgent.AppLauncherTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  import ExUnit.CaptureIO

  alias CodingAgent.AppLauncher

  # A stub app that records its directory and arguments, so no window opens.
  defp stub(path, mode \\ 0o755, status \\ 0) do
    File.mkdir_p!(Path.dirname(path))
    out = path <> ".out"
    File.write!(path, "#!/bin/sh\necho \"$PWD $*\" > '#{out}'\nexit #{status}\n")
    File.chmod!(path, mode)
    path
  end

  defp candidates(tmp) do
    [
      env: stub(Path.join([tmp, "env", "helyx-desktop"])),
      home: stub(Path.join([tmp, "home", ".helyx", "bin", "helyx-desktop"])),
      release: stub(Path.join([tmp, "root", "clients/rust/target/release/helyx-desktop"])),
      debug: stub(Path.join([tmp, "root", "clients/rust/target/debug/helyx-desktop"])),
      path: stub(Path.join([tmp, "path", "helyx-desktop"]))
    ]
  end

  defp env(tmp) do
    %{
      "HELYX_DESKTOP_BIN" => Path.join([tmp, "env", "helyx-desktop"]),
      "HOME" => Path.join(tmp, "home"),
      "PATH" => "#{tmp}/none:#{tmp}/path"
    }
  end

  defp root(tmp), do: Path.join(tmp, "root")

  defp ready(fun), do: send(self(), {:server, fun.(:ok)}) && :sent

  test "resolve/2 takes the first executable in order", %{tmp_dir: tmp} do
    found = candidates(tmp)
    env = env(tmp)

    for {name, bin} <- found do
      assert AppLauncher.resolve(env, root(tmp)) == {:ok, bin}, "#{name}"
      File.rm!(bin)
    end

    assert AppLauncher.resolve(env, root(tmp)) == :error
  end

  test "resolve/2 skips a non-executable or empty HELYX_DESKTOP_BIN", %{tmp_dir: tmp} do
    found = candidates(tmp)
    File.chmod!(found[:env], 0o644)
    assert AppLauncher.resolve(env(tmp), root(tmp)) == {:ok, found[:home]}

    env = %{env(tmp) | "HELYX_DESKTOP_BIN" => ""} |> Map.delete("HOME")
    assert AppLauncher.resolve(env, root(tmp)) == {:ok, found[:release]}
  end

  test "a missing binary returns the build hint and starts no server", %{tmp_dir: tmp} do
    server = fn _fun -> flunk("started a server") end
    opts = [env: %{"PATH" => tmp}, root: root(tmp)]

    assert {:error, hint} = AppLauncher.run("code", tmp, tmp, server, opts)

    assert hint ==
             "no helyx-desktop found; build it with: cd clients/rust && cargo build --release -p helyx-desktop"
  end

  test "an unknown app prints one line on stderr and returns 2", %{tmp_dir: tmp} do
    server = fn _fun -> flunk("started a server") end

    stderr =
      capture_io(:stderr, fn ->
        assert AppLauncher.run("bogus", tmp, tmp, server, env: %{}) == 2
      end)

    assert stderr == "helyx: unknown app \"bogus\"; the apps are code\n"
  end

  test "with wait, the app runs in the directory with the data folder", %{tmp_dir: tmp} do
    bin = stub(Path.join([tmp, "bin", "helyx-desktop"]))
    cwd = File.mkdir_p!(Path.join(tmp, "project")) && Path.join(tmp, "project")
    opts = [env: %{"HELYX_DESKTOP_BIN" => bin}, root: root(tmp), wait: true]

    assert AppLauncher.run("code", "/data", cwd, &ready/1, opts) == :sent
    assert_received {:server, :ok}
    assert File.read!(bin <> ".out") == "#{cwd} /data\n"

    failing = stub(Path.join([tmp, "bad", "helyx-desktop"]), 0o755, 3)
    opts = [env: %{"HELYX_DESKTOP_BIN" => failing}, root: root(tmp), wait: true]
    assert AppLauncher.run("code", "/data", cwd, &ready/1, opts) == :sent
    assert_received {:server, {:error, "helyx-desktop exited with status 3"}}
  end

  test "without wait, the app is detached and its output goes to desktop.log", %{tmp_dir: tmp} do
    bin = stub(Path.join([tmp, "bin", "helyx-desktop"]))
    opts = [env: %{"HELYX_DESKTOP_BIN" => bin}, root: root(tmp)]

    assert AppLauncher.run("code", tmp, tmp, &ready/1, opts) == :sent
    assert_received {:server, :ok}
    assert wait_for(bin <> ".out") == "#{tmp} #{tmp}\n"
    assert File.exists?(Path.join(tmp, "desktop.log"))
  end

  defp wait_for(path, tries \\ 100) do
    case File.read(path) do
      {:ok, text} when text != "" ->
        text

      _ when tries > 0 ->
        Process.sleep(20)
        wait_for(path, tries - 1)
    end
  end
end
