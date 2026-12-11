defmodule CodingAgent.CLITest do
  # Not async: main/1 changes the OS environment of the VM, and an error
  # goes to the shared stderr.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  import ExUnit.CaptureIO

  alias CodingAgent.CLI

  # Runs main/1 and returns its status and the one line it printed on stderr.
  # An open that takes over 500 ms writes the line of the wait first
  # (docs/features/tui-attach.md, decision 17).
  defp error_line(argv) do
    stderr = capture_io(:stderr, fn -> send(self(), {:status, CLI.main(argv)}) end)
    assert_received {:status, 1}

    lines =
      stderr
      |> String.split("\n", trim: true)
      |> Enum.reject(&(&1 == "helyx: loading the session..."))

    assert [line] = lines
    assert "helyx: " <> text = line
    text
  end

  test "bad arguments print one line on stderr and return 1 before starting anything" do
    assert error_line(["--bogus"]) =~ "--bogus"
    assert error_line(["a", "b"]) =~ "at most one directory"
    assert error_line(["/nonexistent/helyx-test-dir"]) =~ "not a directory"

    bad = "/nonexistent/a\e[31mb\nc"

    # Each message shows the bad argument as inspect/1 prints it.
    for {argv, text, shown} <- [
          {[bad], "not a directory", inspect(bad)},
          {["/x", bad], "at most one directory", inspect(["/x", bad])},
          {["--x\e[31m\n"], "unknown option", inspect("--x\e[31m\n")},
          {["--resume=\e[31m\n"], "bad value", ~S("--resume"="\e[31m\n")},
          {["-a\xFF\e[31m\n"], "not UTF-8", ~S("-a\xFF\e[31m\n")},
          {["/x\xFF"], "not UTF-8", ~S("/x\xFF")},
          {["-="], "bad option", ~S(["-="])},
          {["-=value"], "bad option", ~S(["-=value"])},
          {["-=\e[31m\n"], "bad option", ~S(["-=\e[31m\n"])}
        ] do
      message = error_line(argv)
      assert message =~ text
      assert message =~ shown
      assert String.valid?(message)
      refute message =~ ~r/[\x00-\x1F\x7F]/
    end

    assert error_line(["--model"]) =~ ~s("--model"; the options)
    assert error_line(["--resume", "--model", "fake/echo"]) =~ "does not combine"
    assert error_line(["--version", "--bogus"]) =~ "--bogus"
    assert Process.whereis(Helyx.Core) == nil
  end

  test "--help and -h print the usage, every switch, and the exit statuses, and start nothing" do
    help = capture_io(fn -> assert CLI.main(["--help"]) == 0 end)
    assert help =~ "usage: helyx [directory]"
    assert help =~ "exit status"

    for switch <- ~w(--model --resume --new --session --list --all -p --app --version --help),
        do: assert(help =~ ~r/^  #{switch} /m, switch)

    # The help wins over every other switch and argument.
    for argv <- [["-h"], ["--version", "--help"], ["--list", "--session", "x", "a", "b", "-h"]],
        do: assert(capture_io(fn -> assert CLI.main(argv) == 0 end) == help)

    assert error_line(["--help", "--bogus"]) =~ "--help"
    assert Process.whereis(Helyx.Core) == nil
  end

  test "--app and code refuse an unknown app with 2 and other switches with 1, and start nothing" do
    assert help = capture_io(fn -> assert CLI.main(["--help"]) == 0 end)
    assert help =~ "helyx --app code [directory] | helyx code [directory]"

    for argv <- [["--app", "bogus"], ["code", "--app=bogus"], ["--app", "bogus", "."]] do
      stderr = capture_io(:stderr, fn -> assert CLI.main(argv) == 2 end)
      assert stderr == "helyx: unknown app \"bogus\"; the apps are code\n"
    end

    assert error_line(["code", "--model", "fake/echo"]) =~ "--model does not combine with --app"
    assert error_line(["--app", "code", "--list"]) =~ "--list does not combine with --app"
    assert error_line(["code", "a", "b"]) =~ "at most one directory"
    assert error_line(["code", "/nonexistent/helyx-test-dir"]) =~ "not a directory"
    assert Process.whereis(Helyx.Core) == nil
  end

  test "--version prints the source version outside a release" do
    assert capture_io(fn -> assert CLI.main(["--version"]) == 0 end) == "helyx 0.1.0 (source)\n"
  end

  test "--version prints the release version, and the release variables do not reach children" do
    System.put_env("RELEASE_VSN", "0.1.0+abc1234")
    System.put_env("RELEASE_SYS_CONFIG", "/old/sys")
    on_exit(fn -> Enum.each(~w(RELEASE_VSN RELEASE_SYS_CONFIG), &System.delete_env/1) end)

    assert capture_io(fn -> assert CLI.main(["--version", "ignored"]) == 0 end) ==
             "helyx 0.1.0+abc1234\n"

    assert {"", 0} = System.cmd("sh", ["-c", ~S(printf %s "$RELEASE_VSN$RELEASE_SYS_CONFIG")])
  end

  test "a release run takes the lease of its build and removes it at the end",
       %{tmp_dir: root} do
    System.put_env("RELEASE_ROOT", root)
    System.put_env("RELEASE_VSN", "0.1.0+abc1234")
    on_exit(fn -> Enum.each(~w(RELEASE_ROOT RELEASE_VSN), &System.delete_env/1) end)

    assert capture_io(fn -> assert CLI.main(["--version"]) == 0 end) ==
             "helyx 0.1.0+abc1234\n"

    assert File.ls!(root) == []
  end

  test "in a release, the folders of the release leave the start of PATH" do
    # The erlexec of this VM put its erts folder and the bin folder of its
    # root at the start of PATH. A release includes erts, so the root of a
    # release is the root of its VM. The values are not shown on a failure.
    root = to_string(:code.root_dir())
    path = System.get_env("PATH")
    System.put_env("RELEASE_ROOT", root)
    on_exit(fn -> System.put_env("PATH", path) end)

    erts_first? = String.starts_with?(path, root <> "/erts-")
    assert erts_first?
    assert capture_io(fn -> assert CLI.main(["--version"]) == 0 end) =~ "helyx "

    {out, 0} = System.cmd("sh", ["-c", ~S(printf %s "$RELEASE_ROOT$ROOTDIR$BINDIR$EMU$PROGNAME")])
    inherited? = out != ""
    refute inherited?
    release_first? = String.starts_with?(System.get_env("PATH"), root <> "/")
    refute release_first?
  end

  describe "command_env/1" do
    @root "/h/releases/abc"

    # The PATH for commands, from a release environment with `path`.
    defp path_after(path) do
      env = %{
        "PATH" => path,
        "RELEASE_ROOT" => @root,
        "ROOTDIR" => "/r",
        "BINDIR" => "/r/erts/bin",
        "EMU" => "beam",
        "PROGNAME" => "erl",
        "HELYX_LAUNCHER" => "/h/.local/bin/helyx",
        "HOME" => "/h"
      }

      # The launcher is for the client alone: a `mix helyx` that a command
      # runs keeps the path of the node (docs/features/tui-attach.md).
      assert {new_path, deleted} = env |> CLI.command_env() |> Map.new() |> Map.pop!("PATH")

      assert deleted ==
               Map.new(~w(RELEASE_ROOT ROOTDIR BINDIR EMU PROGNAME HELYX_LAUNCHER), &{&1, nil})

      new_path
    end

    test "drops the folders of the release from the start of PATH, and the erlexec variables" do
      # erlexec puts its two folders in front of a PATH without the root, and
      # only its erts folder in front of a PATH with the root.
      assert path_after("#{@root}/erts-16.4/bin:#{@root}/bin:/usr/bin:/bin") == "/usr/bin:/bin"
      assert path_after("#{@root}/erts-16.4/bin:#{@root}/bin:") == ""
      assert path_after("#{@root}/erts-16.4/bin:/usr/bin:#{@root}/bin") == "/usr/bin:#{@root}/bin"

      # Without a PATH, the two folders are the PATH. A folder whose name
      # only starts with the root stays.
      assert path_after("#{@root}/erts-16.4/bin:#{@root}/bin") == nil
      assert path_after("#{@root}x/bin:/bin") == "#{@root}x/bin:/bin"
    end

    test "leaves PATH outside a release" do
      env = %{"PATH" => "/r/erts/bin:/r/bin", "BINDIR" => "/r/erts/bin", "HOME" => "/h"}

      assert env |> CLI.command_env() |> Map.new() == %{
               "PATH" => "/r/erts/bin:/r/bin",
               "BINDIR" => nil
             }

      assert %{} |> CLI.command_env() |> Map.new() == %{"PATH" => nil}
    end
  end

  test "the switches of the list and of the resume by id that do not combine" do
    assert error_line(["--session", "x", "--model", "fake/echo"]) =~
             "--model does not combine with --session; a resumed session keeps its saved model"

    assert error_line(["--session", "x", "/tmp"]) =~
             "a directory argument does not combine with --session"

    assert error_line(["--session", "x", "--resume"]) =~
             "--resume does not combine with --session"

    assert error_line(["--list", "--session", "x"]) =~ "--list does not combine with --session"

    assert error_line(["--list", "--model", "fake/echo"]) =~
             "--list does not combine with --model"

    assert error_line(["--list", "--resume"]) =~ "--list does not combine with --resume"
    assert error_line(["--new", "--resume"]) =~ "--new does not combine with --resume"
    assert error_line(["--new", "--session", "x"]) =~ "--new does not combine with --session"
    assert error_line(["--list", "--new"]) =~ "--list does not combine with --new"

    assert error_line(["--list", "--all", "/tmp"]) =~
             "a directory argument does not combine with --all"

    assert error_line(["--all"]) =~ "--all needs --list"
    assert error_line(["--session"]) =~ ~s("--session"; the options)
    assert Process.whereis(Helyx.Core) == nil

    # --version skips these checks.
    assert capture_io(fn -> assert CLI.main(["--version", "--list", "--session", "x"]) == 0 end) =~
             "helyx "
  end

  describe "--list and --session on a sessions directory" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      sessions = Path.join(dir, "sessions")
      Application.put_env(:coding_agent, :sessions_dir, sessions)
      on_exit(fn -> Application.delete_env(:coding_agent, :sessions_dir) end)
      %{sessions: sessions}
    end

    # A session of `cwd` with the prompt `prompt` (nil for none) at timestamp `mtime`.
    defp session(sessions, cwd, mtime, prompt, model \\ "fake/echo") do
      id = Helyx.Session.Id.new()

      Helyx.Test.SessionFile.with_store(sessions, fn store ->
        {:ok, handle} = Helyx.Test.SessionFile.create(store, id, cwd, model, nil, now: mtime)

        if prompt,
          do:
            Helyx.Test.SessionFile.append_message(handle, Helyx.Message.user(prompt), now: mtime)
      end)

      id
    end

    defp list(argv) do
      out = capture_io(fn -> send(self(), {:status, CLI.main(["--list" | argv])}) end)
      assert_received {:status, 0}
      String.split(out, "\n", trim: true)
    end

    @time ~S(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)

    test "--list prints the sessions of the folder, newest first", %{tmp_dir: dir, sessions: s} do
      old = session(s, dir, 1_000, "fix the\ntests\e[2J")
      new = session(s, dir, 3_000, "second")
      session(s, dir, 4_000, nil)
      session(s, "/elsewhere", 5_000, "other")

      assert [first, second] = list([dir])
      assert first =~ ~r/^#{new}  #{@time}  fake\/echo  second$/
      assert second =~ ~r/^#{old}  #{@time}  fake\/echo  fix the tests\?\[2J$/

      File.cd!(dir, fn -> assert length(list([])) == 2 end)
      assert list([s]) == []
      assert Process.whereis(Helyx.Core) == nil
    end

    test "--list --all puts the folder on each line, and the stored text has a width",
         %{tmp_dir: dir, sessions: s} do
      folder = "/" <> String.duplicate("é", 79) <> "x"
      model = String.duplicate("m", 40) <> "!"
      session(s, dir, 1_000, String.duplicate("é", 60) <> "!", model)

      # A model at the width stays whole. A width counts code points, so a
      # run of combining marks is cut too.
      marks = "e" <> String.duplicate("\u0301", 1_000)
      session(s, folder, 2_000, marks, String.duplicate("é", 40))

      # An empty session is left out.
      session(s, dir, 3_000, nil)

      assert [first, second] = list(["--all"])

      assert first =~
               ~r/  #{String.duplicate("é", 79)}x  #{String.duplicate("é", 40)}  e#{String.duplicate("\u0301", 59)}$/

      assert second =~
               ~r/  #{Regex.escape(String.slice(dir, -80, 80))}  #{String.duplicate("m", 40)}  #{String.duplicate("é", 60)}$/
    end

    # The folder of the session comes from the server (`sessions.live`), and
    # the client reads no file of the data folder (revision of 2026-11-11,
    # docs/features/tui-attach.md).
    test "--session checks the id and the folder of its stored row", %{tmp_dir: dir, sessions: s} do
      id = session(s, Path.join(dir, "gone"), 1_000, "p")
      gone = String.slice(dir <> "/gone", -80, 80)
      assert error_line(["--session", id]) == ~s(not a directory: "#{gone}")

      # About one id in 64 starts with "-". The folder must be absolute, and
      # it is cleaned before it is shown.
      dash = "-" <> String.slice(Helyx.Session.Id.new(), 1, 11)
      control = Helyx.Session.Id.new()
      nul = Helyx.Session.Id.new()

      Helyx.Test.SessionFile.with_store(s, fn store ->
        {:ok, _} = Helyx.Test.SessionFile.create(store, dash, ".", "fake/echo")
        {:ok, _} = Helyx.Test.SessionFile.create(store, control, "/x\t\e[2J", "fake/echo")
        {:ok, _} = Helyx.Test.SessionFile.create(store, nul, "/x\0", "fake/echo")
      end)

      assert error_line(["--session", dash]) == ~s(not a directory: ".")
      assert error_line(["--session", control]) == ~s(not a directory: "/x ?[2J")

      # A folder that a start rejects is rejected by the server.
      assert error_line(["--session", nul]) ==
               "could not start the agent: the directory is not UTF-8 or holds a NUL byte"

      assert error_line(["--", "--session", dash]) =~ "at most one directory"

      # A path in the id is rejected before lookup.
      assert error_line(["--session", "../escaped01"]) == ~s(no session "../escaped01")

      missing = Helyx.Session.Id.new()
      assert error_line(["--session", missing]) == ~s(no session "#{missing}")
      assert Process.whereis(Helyx.Core) == nil
    end

    # The test of the lock of the data folder needs perl
    # (docs/features/tui-attach.md, decision 1). The folder is there, so the
    # lock test of the client answers first. The value of PATH is not shown
    # on a failure.
    test "with no perl on PATH, helyx prints the lock line", %{tmp_dir: dir, sessions: s} do
      id = session(s, dir, 1_000, "p")
      empty = Path.join(dir, "no-perl")
      File.mkdir_p!(empty)
      path = System.get_env("PATH")
      on_exit(fn -> System.put_env("PATH", path) end)
      System.put_env("PATH", empty)

      lock = error_line([dir])

      assert lock ==
               "could not test the lock of the data folder: perl is not on the PATH; " <>
                 "Helyx needs it for its file locks"

      for id <- [id, Helyx.Session.Id.new(), "../x"] do
        assert error_line(["--session", id]) == lock
      end

      assert Process.whereis(Helyx.Core) == nil
    end
  end

  describe "new" do
    test "creates a product repo in --dir with the picked platforms and plugins",
         %{tmp_dir: dir} do
      target = Path.join(dir, "crm")

      out =
        capture_io(fn ->
          assert CLI.main(
                   ~w(new crm --dir #{target} --platforms server,mobile --plugins memory,skills)
                 ) == 0
        end)

      assert out =~ "Created the product crm in #{target}."
      assert out =~ "mix deps.get"
      assert File.regular?(Path.join(target, "lib/crm.ex"))
      assert File.regular?(Path.join(target, "ui/mobile/product.ts"))
      refute File.exists?(Path.join(target, "ui/desktop"))

      assert {:ok, manifest} = Helyx.ProductAgent.read_manifest(target)
      assert manifest.platforms == ["server", "mobile"]
      assert manifest.plugins == ["memory", "skills"]
      assert File.read!(Path.join(target, "mix.exs")) =~ ~s({:helyx, "~> 0.1"})
      assert Process.whereis(Helyx.Core) == nil
    end

    test "defaults to ./name, every platform, and no plugin", %{tmp_dir: dir} do
      File.cd!(dir, fn ->
        capture_io(fn -> assert CLI.main(["new", "notes", "--plugins", " memory , "]) == 0 end)
      end)

      target = Path.join(dir, "notes")
      assert {:ok, manifest} = Helyx.ProductAgent.read_manifest(target)
      assert manifest.platforms == ["server", "desktop", "mobile"]
      assert manifest.plugins == ["memory"]
      assert File.regular?(Path.join(target, "ui/desktop/product.ts"))
    end

    test "bad input prints one line, returns 1, and writes nothing", %{tmp_dir: dir} do
      target = Path.join(dir, "out")

      assert error_line(["new"]) =~ "new takes one product name, got: []"
      assert error_line(["new", "a", "b"]) =~ ~s(new takes one product name, got: ["a", "b"])
      assert error_line(["new", "Bad-Name", "--dir", target]) =~ "not a valid app name"
      assert error_line(["new", "helyx", "--dir", target]) =~ "taken by Helyx"

      assert error_line(["new", "crm", "--dir", target, "--platforms", "ios"]) =~
               ~s(unknown platform "ios")

      assert error_line(["new", "crm", "--dir", target, "--platforms", ","]) =~
               "pick at least one platform"

      assert error_line(["new", "crm", "--dir", target, "--plugins", "bogus"]) =~
               ~s(unknown plugin "bogus")

      assert error_line(["new", "crm", "--dir", target, "--model", "fake/echo"]) =~
               "--model does not combine with new"

      refute File.exists?(target)

      File.mkdir_p!(target)
      File.write!(Path.join(target, "keep"), "")
      assert error_line(["new", "crm", "--dir", target]) =~ "is not empty"
      assert File.ls!(target) == ["keep"]
    end

    test "its switches need new, and the help lists them" do
      assert error_line(["--dir", "x"]) =~ "--dir needs new"
      assert error_line(["--platforms", "server"]) =~ "--platforms needs new"
      assert error_line(["--plugins", "memory"]) =~ "--plugins needs new"

      help = capture_io(fn -> assert CLI.main(["new", "--help"]) == 0 end)
      assert help =~ "helyx new name [--dir path] [--platforms list] [--plugins list]"

      for switch <- ~w(--dir --platforms --plugins),
          do: assert(help =~ ~r/^  #{switch} /m, switch)
    end
  end
end
