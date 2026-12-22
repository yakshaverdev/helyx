defmodule CodingAgent.CLITest do
  # Not async: main/1 mutates VM OS env and writes errors to shared stderr.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  import ExUnit.CaptureIO

  alias CodingAgent.CLI
  alias Helyx.ProductAgent
  alias Helyx.Session.Id
  alias Helyx.Test.SessionFile

  @time ~S(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)

  defp error_line(argv) do
    stderr = capture_io(:stderr, fn -> send(self(), {:status, CLI.main(argv)}) end)
    assert_received {:status, 1}

    lines =
      stderr
      |> String.split("\n", trim: true)
      |> Enum.reject(&(&1 == "helyx: loading the session..."))

    assert ["helyx: " <> text] = lines
    text
  end

  defp use_sessions_dir(dir) do
    Application.put_env(:coding_agent, :sessions_dir, dir)
    on_exit(fn -> Application.delete_env(:coding_agent, :sessions_dir) end)
    dir
  end

  defp session(sessions, cwd, mtime, prompt, model \\ "fake/echo") do
    id = Id.new()

    SessionFile.with_store(sessions, fn store ->
      {:ok, h} = SessionFile.create(store, id, cwd, model, nil, now: mtime)
      if prompt, do: SessionFile.append_message(h, Helyx.Message.user(prompt), now: mtime)
    end)

    id
  end

  defp list(argv) do
    out = capture_io(fn -> send(self(), {:status, CLI.main(["--list" | argv])}) end)
    assert_received {:status, 0}
    String.split(out, "\n", trim: true)
  end

  test "bad arguments, flag conflicts, and unknown apps fail before starting Core" do
    bad = "/nonexistent/a\e[31mb\nc"

    for {argv, expected} <- [
          {["--model"], ~s("--model"; the options)},
          {["--session"], ~s("--session"; the options)},
          {["--version", "--bogus"], "--bogus"},
          {["--help", "--bogus"], "--help"},
          {[bad], "not a directory: #{inspect(bad)}"},
          {["/x\xFF"], ~S(not UTF-8: "/x\xFF")},
          {["/x", bad], "at most one directory argument, got: #{inspect(["/x", bad])}"},
          {["--x\e[31m\n"], ~S(unknown option or bad value: "--x\e[31m\n")},
          {["--resume=\e[31m\n"], ~S(unknown option or bad value: "--resume"="\e[31m\n")},
          {["-a\xFF\e[31m\n"], ~S(not UTF-8: "-a\xFF\e[31m\n")},
          {["-=\e[31m\n"], ~S(bad option in ["-=\e[31m\n"])}
        ] do
      msg = error_line(argv)
      assert msg =~ expected and String.valid?(msg), inspect(argv)
      refute msg =~ ~r/[\x00-\x1F\x7F]/, inspect(argv)
    end

    for {argv, expected} <- [
          {["--resume", "--model", "fake/echo"], "--model does not combine with --resume"},
          {["--session", "x", "--model", "fake/echo"],
           "--model does not combine with --session; a resumed session keeps its saved model"},
          {["--session", "x", "/tmp"], "a directory argument does not combine with --session"},
          {["--session", "x", "--resume"], "--resume does not combine with --session"},
          {["--new", "--resume"], "--new does not combine with --resume"},
          {["--new", "--session", "x"], "--new does not combine with --session"},
          {["--list", "--new"], "--list does not combine with --new"},
          {["--list", "--model", "fake/echo"], "--list does not combine with --model"},
          {["--list", "--resume"], "--list does not combine with --resume"},
          {["--list", "--session", "x"], "--list does not combine with --session"},
          {["--list", "--all", "/tmp"], "a directory argument does not combine with --all"},
          {["--all"], "--all needs --list"},
          {["code", "--model", "fake/echo"], "--model does not combine with --app"},
          {["--app", "code", "--list"], "--list does not combine with --app"},
          {["code", "a", "b"], "at most one directory"},
          {["code", "/nonexistent/helyx-test-dir"], "not a directory"},
          {["--dir", "x"], "--dir needs new"},
          {["--platforms", "server"], "--platforms needs new"},
          {["--plugins", "memory"], "--plugins needs new"}
        ],
        do: assert(error_line(argv) =~ expected, inspect(argv))

    for argv <- [["--app", "bogus"], ["code", "--app=bogus"], ["--app", "bogus", "."]] do
      stderr = capture_io(:stderr, fn -> assert CLI.main(argv) == 2 end)
      assert stderr == ~s(helyx: unknown app "bogus"; the apps are code\n), inspect(argv)
    end

    assert Process.whereis(Helyx.Core) == nil
  end

  test "--help and -h print usage, every switch, and exit statuses without starting Core" do
    help = capture_io(fn -> assert CLI.main(["--help"]) == 0 end)
    assert help =~ "usage: helyx [directory]" and help =~ "exit status"
    assert help =~ "helyx --app code [directory] | helyx code [directory]"
    assert help =~ "helyx new name [--dir path] [--platforms list] [--plugins list]"

    for switch <-
          ~w(--model --resume --new --session --list --all -p --app --dir --platforms) ++
            ~w(--plugins --version --help),
        do: assert(help =~ ~r/^  #{switch} /m, switch)

    for argv <- [
          ["-h"],
          ["--version", "--help"],
          ["--list", "--session", "x", "a", "b", "-h"],
          ["new", "--help"]
        ] do
      assert capture_io(fn -> assert CLI.main(argv) == 0 end) == help, inspect(argv)
    end

    assert Process.whereis(Helyx.Core) == nil
  end

  test "--version and release runs strip env, drop release PATH, and release leases",
       %{tmp_dir: root} do
    path = System.get_env("PATH")

    on_exit(fn ->
      System.put_env("PATH", path)
      Enum.each(~w(RELEASE_ROOT RELEASE_VSN RELEASE_SYS_CONFIG), &System.delete_env/1)
    end)

    assert capture_io(fn -> assert CLI.main(["--version"]) == 0 end) == "helyx 0.1.0 (source)\n"

    System.put_env(%{
      "RELEASE_ROOT" => root,
      "RELEASE_VSN" => "0.1.0+abc1234",
      "RELEASE_SYS_CONFIG" => "/old/sys"
    })

    vsn = capture_io(fn -> assert CLI.main(["--version", "--list", "--session", "x"]) == 0 end)
    assert vsn == "helyx 0.1.0+abc1234\n" and File.ls!(root) == []
    assert {"", 0} = System.cmd("sh", ["-c", ~S(printf %s "$RELEASE_VSN$RELEASE_SYS_CONFIG")])

    code_root = to_string(:code.root_dir())
    erts_first? = String.starts_with?(path, code_root <> "/erts-")
    assert erts_first?
    System.put_env("RELEASE_ROOT", code_root)
    assert capture_io(fn -> assert CLI.main(["--version"]) == 0 end) =~ "helyx "

    {out, 0} = System.cmd("sh", ["-c", ~S(printf %s "$RELEASE_ROOT$ROOTDIR$BINDIR$EMU$PROGNAME")])
    inherited? = out != ""
    release_first? = String.starts_with?(System.get_env("PATH"), code_root <> "/")
    refute inherited? or release_first?
  end

  test "command_env/1 strips release PATH prefixes and erlexec variables" do
    root = "/h/releases/abc"
    deleted_vars = ~w(RELEASE_ROOT ROOTDIR BINDIR EMU PROGNAME HELYX_LAUNCHER)

    base =
      deleted_vars
      |> Map.new(&{&1, "/r"})
      |> Map.merge(%{"RELEASE_ROOT" => root, "HOME" => "/h"})

    for {path, expected} <- [
          {"#{root}/erts-16.4/bin:#{root}/bin:/usr/bin:/bin", "/usr/bin:/bin"},
          {"#{root}/erts-16.4/bin:#{root}/bin:", ""},
          {"#{root}/erts-16.4/bin:/usr/bin:#{root}/bin", "/usr/bin:#{root}/bin"},
          {"#{root}/erts-16.4/bin:#{root}/bin", nil},
          {"#{root}x/bin:/bin", "#{root}x/bin:/bin"}
        ] do
      env = Map.put(base, "PATH", path)
      {new_path, deleted} = env |> CLI.command_env() |> Map.new() |> Map.pop!("PATH")
      assert new_path == expected, inspect(path)
      assert deleted == Map.new(deleted_vars, &{&1, nil}), inspect(path)
    end

    outside = %{"PATH" => "/r/erts/bin:/r/bin", "BINDIR" => "/r/erts/bin", "HOME" => "/h"}
    assert Map.new(CLI.command_env(outside)) == %{"PATH" => outside["PATH"], "BINDIR" => nil}
    assert Map.new(CLI.command_env(%{})) == %{"PATH" => nil}
  end

  test "--list prints folder sessions newest first and --all truncates by code points",
       %{tmp_dir: dir} do
    s = use_sessions_dir(Path.join(dir, "sessions"))
    old = session(s, dir, 1_000, "fix the\ntests\e[2J")
    new = session(s, dir, 3_000, "second")
    session(s, dir, 4_000, nil)
    session(s, "/elsewhere", 5_000, "other")

    assert [first, second] = list([dir])
    assert first =~ ~r/^#{new}  #{@time}  fake\/echo  second$/
    assert second =~ ~r/^#{old}  #{@time}  fake\/echo  fix the tests\?\[2J$/
    File.cd!(dir, fn -> assert length(list([])) == 2 end)
    assert list([s]) == []

    all_s = use_sessions_dir(Path.join(dir, "all-sessions"))
    [e40, e60, e79] = Enum.map([40, 60, 79], &String.duplicate("é", &1))
    m40 = String.duplicate("m", 40)
    session(all_s, dir, 1_000, e60 <> "!", m40 <> "!")
    session(all_s, "/" <> e79 <> "x", 2_000, "e" <> String.duplicate("\u0301", 1_000), e40)
    session(all_s, dir, 3_000, nil)

    assert [a1, a2] = list(["--all"])
    assert a1 =~ ~r/  #{e79}x  #{e40}  e#{String.duplicate("\u0301", 59)}$/
    assert a2 =~ ~r/  #{Regex.escape(String.slice(dir, -80, 80))}  #{m40}  #{e60}$/
    assert Process.whereis(Helyx.Core) == nil
  end

  test "--session validates id and directory, and missing perl prints the lock error",
       %{tmp_dir: dir} do
    s = use_sessions_dir(Path.join(dir, "sessions"))
    id = session(s, Path.join(dir, "gone"), 1_000, "p")
    live_id = session(s, dir, 2_000, "ok")
    gone = String.slice(dir <> "/gone", -80, 80)
    dash = "-" <> String.slice(Id.new(), 1, 11)
    [control, nul, missing] = for _ <- 1..3, do: Id.new()

    SessionFile.with_store(s, fn store ->
      {:ok, _} = SessionFile.create(store, dash, ".", "fake/echo")
      {:ok, _} = SessionFile.create(store, control, "/x\t\e[2J", "fake/echo")
      {:ok, _} = SessionFile.create(store, nul, "/x\0", "fake/echo")
    end)

    for {argv, expected} <- [
          {["--session", id], ~s(not a directory: "#{gone}")},
          {["--session", dash], ~s(not a directory: ".")},
          {["--session", control], ~s(not a directory: "/x ?[2J")},
          {["--session", nul],
           "could not start the agent: the directory is not UTF-8 or holds a NUL byte"},
          {["--session", "../escaped01"], ~s(no session "../escaped01")},
          {["--session", missing], ~s(no session "#{missing}")}
        ],
        do: assert(error_line(argv) == expected, inspect(argv))

    assert error_line(["--", "--session", dash]) =~ "at most one directory"

    empty = Path.join(dir, "no-perl")
    File.mkdir_p!(empty)
    path = System.get_env("PATH")
    on_exit(fn -> System.put_env("PATH", path) end)
    System.put_env("PATH", empty)

    lock = error_line([dir])

    assert lock ==
             "could not test the lock of the data folder: perl is not on the PATH; " <>
               "Helyx needs it for its file locks"

    for target <- [live_id, Id.new(), "../x"] do
      assert error_line(["--session", target]) == lock, target
    end

    assert Process.whereis(Helyx.Core) == nil
  end

  test "new scaffolds a product repo with explicit options or defaults", %{tmp_dir: dir} do
    target = Path.join(dir, "crm")
    argv = ~w(new crm --dir #{target} --platforms server,mobile --plugins memory,skills)
    out = capture_io(fn -> assert CLI.main(argv) == 0 end)

    assert out =~ "Created the product crm in #{target}." and out =~ "mix deps.get"
    assert File.regular?(Path.join(target, "lib/crm.ex"))
    assert File.regular?(Path.join(target, "ui/mobile/product.ts"))
    refute File.exists?(Path.join(target, "ui/desktop"))
    assert File.read!(Path.join(target, "mix.exs")) =~ ~s({:helyx, "~> 0.1"})

    assert {:ok, %{platforms: ["server", "mobile"], plugins: ["memory", "skills"]}} =
             ProductAgent.read_manifest(target)

    File.cd!(dir, fn ->
      capture_io(fn -> assert CLI.main(["new", "notes", "--plugins", " memory , "]) == 0 end)
    end)

    notes = Path.join(dir, "notes")
    assert File.regular?(Path.join(notes, "ui/desktop/product.ts"))

    assert {:ok, %{platforms: ["server", "desktop", "mobile"], plugins: ["memory"]}} =
             ProductAgent.read_manifest(notes)

    assert Process.whereis(Helyx.Core) == nil
  end

  test "new rejects bad input with status 1 and writes nothing", %{tmp_dir: dir} do
    target = Path.join(dir, "out")

    for {argv, expected} <- [
          {["new"], "new takes one product name, got: []"},
          {["new", "a", "b"], ~s(new takes one product name, got: ["a", "b"])},
          {["new", "Bad-Name", "--dir", target], "not a valid app name"},
          {["new", "helyx", "--dir", target], "taken by Helyx"},
          {["new", "crm", "--dir", target, "--platforms", "ios"], ~s(unknown platform "ios")},
          {["new", "crm", "--dir", target, "--platforms", ","], "pick at least one platform"},
          {["new", "crm", "--dir", target, "--plugins", "bogus"], ~s(unknown plugin "bogus")},
          {["new", "crm", "--dir", target, "--model", "fake/echo"],
           "--model does not combine with new"}
        ],
        do: assert(error_line(argv) =~ expected, inspect(argv))

    refute File.exists?(target)
    File.mkdir_p!(target)
    File.write!(Path.join(target, "keep"), "")
    assert error_line(["new", "crm", "--dir", target]) =~ "is not empty"
    assert File.ls!(target) == ["keep"]
  end
end
