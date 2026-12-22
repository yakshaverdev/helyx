defmodule Helyx.TUI.FooterTest do
  # The footer rows (#484): row 1 from `location/2` and git branch, and row 2
  # model, state, queue/background counts, loading state, and error reasons.
  use ExUnit.Case, async: true

  import Helyx.Test.TUIRender

  alias Helyx.TUI.Footer

  # Directory outside the repository (ExUnit's tmp_dir is inside this repo).
  defp outside do
    dir = Path.join(System.tmp_dir!(), "footer_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp fake_git(dir, body) do
    path = Path.join(dir, "git")
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
    path
  end

  @load_polls 40
  @load_git_ms 900

  defp gone?(_os_pid, 0), do: false

  defp gone?(os_pid, tries) do
    case System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true) do
      {_, 0} ->
        Process.sleep(50)
        gone?(os_pid, tries - 1)

      {_, _gone} ->
        true
    end
  end

  defp wait_for_file(_path, 0), do: false

  defp wait_for_file(path, tries) do
    with false <- File.exists?(path) do
      Process.sleep(50)
      wait_for_file(path, tries - 1)
    end
  end

  defp git!(args), do: {_, 0} = System.cmd("git", args, stderr_to_stdout: true)

  defp rows(location, vm, busy \\ nil, scroll \\ nil) do
    %{text: lines} = Footer.widget(location, vm, busy, scroll, nil)
    line_texts(lines)
  end

  test "location/2 and widget/5-6 format home/branch sanitization, loading, queue/background counts, and reasons" do
    # Location formatting, control-char/invalid-UTF-8 sanitization, and ~ home prefix.
    assert Footer.location("/x", "main") == "/x (main)"
    assert Footer.location("/x", nil) == "/x"
    assert Footer.location("/d\e[31m", "a\xFFb" <> <<0x202E::utf8>>) == "/d?[31m (a?b?)"

    home = System.user_home!()
    assert Footer.location(home, nil) == "~"
    assert Footer.location(Path.join(home, "no_such_dir_484"), "b") == "~/no_such_dir_484 (b)"
    assert Footer.location(home <> "x484", nil) == home <> "x484"

    # Loading state, idle/busy/scrolled, queue & background counts, and dim styling.
    vm = view_model([], "fake/m")
    %{text: loading_lines} = Footer.widget("~", vm, nil, nil, nil, true)
    assert [_row1, "loading the session · fake/m · idle"] = line_texts(loading_lines)
    assert rows("~/p (main)", vm) == ["~/p (main)", "fake/m · idle"]

    queued = %{vm | queue: %{vm.queue | steers: 1, follow_ups: 2}}

    assert rows("~/p", queued, %{elapsed: 3_050}, {0, 0}) == [
             "~/p",
             "fake/m · ⠋ 3s · queued 1+2 · scrolled"
           ]

    assert rows("~", %{vm | queue: %{vm.queue | running: 1}}) == [
             "~",
             "fake/m · idle · 1 running"
           ]

    all = %{vm | queue: %{steers: 1, follow_ups: 0, running: 2, held: 3, waiting: 4}}

    assert rows("~", all) == [
             "~",
             "fake/m · idle · queued 1+0 · 2 running · 3 held · 4 waiting"
           ]

    %{text: [_row1, %{spans: spans}]} = Footer.widget("~", all, nil, nil, nil)
    assert Enum.uniq_by(spans, & &1.style) |> Enum.map(& &1.style.modifiers) == [[:dim]]

    assert rows("~", %{vm | queue: %{vm.queue | waiting: 1}}, nil, {0, 0}) == [
             "~",
             "fake/m · idle · 1 waiting · scrolled"
           ]

    # Error reason precedes row 2 in red.
    rejected = Helyx.TUI.ViewModel.reject(vm, "not sent: the queue is full")
    %{text: [_row1, %{spans: [reason | _]}]} = Footer.widget("~", rejected, nil, nil, nil)
    assert {reason.content, reason.style.fg} == {"✕ not sent: the queue is full ", :red}
    assert rows("~", rejected) == ["~", "✕ not sent: the queue is full fake/m · idle"]
  end

  describe "branch/1" do
    @describetag :tmp_dir

    test "reads repo/subdir branch, handles missing/non-repo/error/empty git, and cuts output at 256 bytes",
         %{tmp_dir: dir} do
      repo = outside()
      git!(["init", "-q", "-b", "one", repo])
      File.mkdir_p!(Path.join(repo, "sub"))
      assert Footer.branch(repo) == "one"
      assert Footer.branch(Path.join(repo, "sub")) == "one"

      git!(["-C", repo, "symbolic-ref", "HEAD", "refs/heads/feat/two"])
      assert Footer.branch(repo) == "feat/two"

      non_repo = outside()
      assert Footer.branch(non_repo) == nil
      assert Footer.branch(Path.join(non_repo, "missing")) == nil
      assert Footer.branch(non_repo, nil, 2000) == nil
      assert Footer.branch(dir, fake_git(dir, "echo main; exit 1\n"), 2000) == nil
      assert Footer.branch(dir, fake_git(dir, "exit 0\n"), 2000) == nil

      # Output cut at 256 bytes (including splitting a 2-byte UTF-8 char).
      for {n, expected} <- [{255, 255}, {256, 256}, {300, 256}] do
        git = fake_git(dir, "printf '%0#{n}d\\n' 0\n")
        assert Footer.branch(dir, git, 2000) == String.duplicate("0", expected)
      end

      cut = Footer.branch(dir, fake_git(dir, "printf '%0255d\\303\\251\\n' 0\n"), 2000)
      assert byte_size(cut) == 256
      assert Footer.location("/x", cut) == "/x (#{String.duplicate("0", 255)}?)"
    end

    test "a git that does not end in time is killed and gives nil", %{tmp_dir: dir} do
      pid_file = Path.join(dir, "pid")
      git = fake_git(dir, "echo $$ > #{pid_file}\nexec sleep 30\n")
      assert Footer.branch(dir, git, @load_git_ms) == nil
      assert gone?(File.read!(pid_file) |> String.trim(), @load_polls)
    end

    test "a git whose caller dies is killed", %{tmp_dir: dir} do
      pid_file = Path.join(dir, "pid")
      git = fake_git(dir, "echo $$ > #{pid_file}\nexec sleep 30\n")
      caller = spawn(fn -> Footer.branch(dir, git, 30_000) end)
      assert wait_for_file(pid_file, @load_polls)
      Process.exit(caller, :kill)
      assert gone?(File.read!(pid_file) |> String.trim(), @load_polls)
    end
  end
end
