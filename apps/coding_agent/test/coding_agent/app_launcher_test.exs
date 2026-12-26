defmodule CodingAgent.AppLauncherTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  import ExUnit.CaptureIO
  import Helyx.Test.Events, only: [wait_until: 1]

  alias CodingAgent.AppLauncher

  defp stub(path, mode \\ 0o755, status \\ 0) do
    File.mkdir_p!(Path.dirname(path))
    line = "$PWD $* data=$HELYX_DATA_DIR cwd=$HELYX_INITIAL_CWD"
    File.write!(path, "#!/bin/sh\necho \"#{line}\" > '#{path}.out'\nexit #{status}\n")
    File.chmod!(path, mode)
    path
  end

  defp launch(bin, dir, cwd, root, extra \\ []) do
    opts = [env: %{"HELYX_DESKTOP_BIN" => bin}, root: root] ++ extra

    ready = fn fun ->
      send(self(), {:server, fun.(:ok)})
      :sent
    end

    assert AppLauncher.run("code", dir, cwd, ready, opts) == :sent
    assert_received {:server, reply}
    reply
  end

  test "resolve/3 follows precedence, skips non-executables/empty env, and ignores legacy",
       %{tmp_dir: tmp} do
    {root, apps} = {Path.join(tmp, "root"), Path.join(tmp, "apps")}
    tauri = "root/clients/desktop/src-tauri/target"
    _legacy = stub(Path.join([root, "clients/rust/target/debug/helyx-desktop"]))
    assert AppLauncher.resolve(%{"PATH" => "#{tmp}/none"}, root, apps) == :error

    found =
      for {name, rel} <- [
            env: "env/helyx-code",
            bundle: "apps/Helyx Code.app/Contents/MacOS/helyx-code",
            desktop_bundle: "apps/Helyx.app/Contents/MacOS/helyx-desktop",
            home: "home/.helyx/bin/helyx-code",
            release: "#{tauri}/release/helyx-code",
            release_desktop: "#{tauri}/release/helyx-desktop",
            debug: "#{tauri}/debug/helyx-code",
            path: "path/helyx-code"
          ],
          do: {name, stub(Path.join(tmp, rel))}

    env = %{
      "HELYX_DESKTOP_BIN" => found[:env],
      "HOME" => "#{tmp}/home",
      "PATH" => "#{tmp}/none:#{tmp}/path"
    }

    File.chmod!(found[:env], 0o644)
    assert AppLauncher.resolve(env, root, apps) == {:ok, found[:bundle]}
    File.chmod!(found[:env], 0o755)

    no_home = Map.delete(%{env | "HELYX_DESKTOP_BIN" => ""}, "HOME")
    assert AppLauncher.resolve(no_home, root, Path.join(tmp, "none")) == {:ok, found[:release]}

    for {name, bin} <- found do
      assert AppLauncher.resolve(env, root, apps) == {:ok, bin}, "#{name}"
      File.rm!(bin)
    end

    assert AppLauncher.resolve(env, root, apps) == :error
  end

  test "missing binary and unknown app fail without starting a server", %{tmp_dir: tmp} do
    server = fn _fun -> flunk("started a server") end
    opts = [env: %{"PATH" => tmp}, root: Path.join(tmp, "r"), applications: Path.join(tmp, "a")]

    assert AppLauncher.run("code", tmp, tmp, server, opts) ==
             {:error,
              "no helyx-code or helyx-desktop found; build Helyx Code with: " <>
                "cd clients/desktop && npm install && " <>
                "HELYX_ENTRY=../../apps/coding_agent/clients/desktop/main.tsx npm run tauri build"}

    stderr =
      capture_io(:stderr, fn ->
        assert AppLauncher.run("bogus", tmp, tmp, server, env: %{}) == 2
      end)

    assert stderr == ~s(helyx: unknown app "bogus"; the apps are code\n)
  end

  test "run/5 runs in foreground with wait and detaches to desktop.log without wait",
       %{tmp_dir: tmp} do
    {root, cwd} = {Path.join(tmp, "root"), Path.join(tmp, "project")}
    File.mkdir_p!(cwd)

    ok_bin = stub(Path.join([tmp, "bin", "helyx-code"]))
    assert launch(ok_bin, "/data", cwd, root, wait: true) == :ok
    assert File.read!(ok_bin <> ".out") == "#{cwd} /data data=/data cwd=#{cwd}\n"

    bad_bin = stub(Path.join([tmp, "bad", "helyx-code"]), 0o755, 3)

    assert launch(bad_bin, "/data", cwd, root, wait: true) ==
             {:error, "helyx-code exited with status 3"}

    detached = stub(Path.join([tmp, "bg", "helyx-code"]))
    assert launch(detached, tmp, cwd, root) == :ok
    out = detached <> ".out"
    wait_until(fn -> match?({:ok, text} when text != "", File.read(out)) end)
    assert File.read!(out) == "#{cwd} #{tmp} data=#{tmp} cwd=#{cwd}\n"
    assert File.exists?(Path.join(tmp, "desktop.log"))
  end
end
