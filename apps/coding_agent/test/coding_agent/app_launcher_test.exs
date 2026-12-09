defmodule CodingAgent.AppLauncherTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  import ExUnit.CaptureIO

  alias CodingAgent.AppLauncher

  # A stub app that records its directory, its arguments, and the folders of
  # its environment, so no window opens.
  defp stub(path, mode \\ 0o755, status \\ 0) do
    File.mkdir_p!(Path.dirname(path))
    out = path <> ".out"
    line = "$PWD $* data=$HELYX_DATA_DIR cwd=$HELYX_INITIAL_CWD"
    File.write!(path, "#!/bin/sh\necho \"#{line}\" > '#{out}'\nexit #{status}\n")
    File.chmod!(path, mode)
    path
  end

  # Each place of the lookup, in its order: the Tauri app first, then the
  # older `helyx-desktop`.
  defp candidates(tmp) do
    tauri = "root/clients/desktop/src-tauri/target"

    [
      env: stub(Path.join([tmp, "env", "helyx-code"])),
      bundle: stub(Path.join([tmp, "apps", "Helyx Code.app/Contents/MacOS/helyx-code"])),
      home: stub(Path.join([tmp, "home", ".helyx", "bin", "helyx-code"])),
      release: stub(Path.join([tmp, tauri, "release/helyx-code"])),
      debug: stub(Path.join([tmp, tauri, "debug/helyx-code"])),
      path: stub(Path.join([tmp, "path", "helyx-code"])),
      legacy_home: stub(Path.join([tmp, "home", ".helyx", "bin", "helyx-desktop"])),
      legacy_release: stub(Path.join([tmp, "root", "clients/rust/target/release/helyx-desktop"])),
      legacy_debug: stub(Path.join([tmp, "root", "clients/rust/target/debug/helyx-desktop"])),
      legacy_path: stub(Path.join([tmp, "path", "helyx-desktop"]))
    ]
  end

  defp env(tmp) do
    %{
      "HELYX_DESKTOP_BIN" => Path.join([tmp, "env", "helyx-code"]),
      "HOME" => Path.join(tmp, "home"),
      "PATH" => "#{tmp}/none:#{tmp}/path"
    }
  end

  defp root(tmp), do: Path.join(tmp, "root")
  defp apps(tmp), do: Path.join(tmp, "apps")

  defp ready(fun), do: send(self(), {:server, fun.(:ok)}) && :sent

  test "resolve/2 takes the first executable in order", %{tmp_dir: tmp} do
    found = candidates(tmp)
    env = env(tmp)

    for {name, bin} <- found do
      assert AppLauncher.resolve(env, root(tmp), apps(tmp)) == {:ok, bin}, "#{name}"
      File.rm!(bin)
    end

    assert AppLauncher.resolve(env, root(tmp), apps(tmp)) == :error
  end

  test "resolve/2 skips a non-executable or empty HELYX_DESKTOP_BIN", %{tmp_dir: tmp} do
    found = candidates(tmp)
    File.chmod!(found[:env], 0o644)
    assert AppLauncher.resolve(env(tmp), root(tmp), apps(tmp)) == {:ok, found[:bundle]}

    File.rm!(found[:bundle])
    env = %{env(tmp) | "HELYX_DESKTOP_BIN" => ""} |> Map.delete("HOME")
    assert AppLauncher.resolve(env, root(tmp), apps(tmp)) == {:ok, found[:release]}
  end

  test "resolve/3 falls back to helyx-desktop when no helyx-code is found", %{tmp_dir: tmp} do
    legacy = stub(Path.join([tmp, "root", "clients/rust/target/debug/helyx-desktop"]))
    env = %{"PATH" => "#{tmp}/none"}
    assert AppLauncher.resolve(env, root(tmp), apps(tmp)) == {:ok, legacy}

    tauri = stub(Path.join([tmp, "root", "clients/desktop/src-tauri/target/debug/helyx-code"]))
    assert AppLauncher.resolve(env, root(tmp), apps(tmp)) == {:ok, tauri}
  end

  test "a missing binary returns the build hint and starts no server", %{tmp_dir: tmp} do
    server = fn _fun -> flunk("started a server") end
    opts = [env: %{"PATH" => tmp}, root: root(tmp), applications: apps(tmp)]

    assert {:error, hint} = AppLauncher.run("code", tmp, tmp, server, opts)

    assert hint ==
             "no helyx-code found; build Helyx Code with: " <>
               "cd clients/desktop && npm install && npm run tauri build"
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
    bin = stub(Path.join([tmp, "bin", "helyx-code"]))
    cwd = File.mkdir_p!(Path.join(tmp, "project")) && Path.join(tmp, "project")
    opts = [env: %{"HELYX_DESKTOP_BIN" => bin}, root: root(tmp), wait: true]

    assert AppLauncher.run("code", "/data", cwd, &ready/1, opts) == :sent
    assert_received {:server, :ok}
    assert File.read!(bin <> ".out") == "#{cwd} /data data=/data cwd=#{cwd}\n"

    failing = stub(Path.join([tmp, "bad", "helyx-code"]), 0o755, 3)
    opts = [env: %{"HELYX_DESKTOP_BIN" => failing}, root: root(tmp), wait: true]
    assert AppLauncher.run("code", "/data", cwd, &ready/1, opts) == :sent
    assert_received {:server, {:error, "helyx-code exited with status 3"}}
  end

  test "without wait, the app is detached and its output goes to desktop.log", %{tmp_dir: tmp} do
    bin = stub(Path.join([tmp, "bin", "helyx-code"]))
    cwd = File.mkdir_p!(Path.join(tmp, "project")) && Path.join(tmp, "project")
    opts = [env: %{"HELYX_DESKTOP_BIN" => bin}, root: root(tmp)]

    assert AppLauncher.run("code", tmp, cwd, &ready/1, opts) == :sent
    assert_received {:server, :ok}
    assert wait_for(bin <> ".out") == "#{cwd} #{tmp} data=#{tmp} cwd=#{cwd}\n"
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
