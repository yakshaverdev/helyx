defmodule Helyx.Hook.CheckpointTest do
  # The checkpoint hook: a settle in a git work tree captures the turn, and
  # every other settle changes nothing and still settles.
  use ExUnit.Case, async: true

  alias Helyx.Hook.Checkpoint

  @moduletag :tmp_dir
  @moduletag :integration

  defp settle(cwd, turn_id \\ "t1"),
    do: %{session_id: "s1", turn_id: turn_id, stop_reason: :stop, cwd: cwd}

  test "a settle in a git work tree captures the checkpoint of the turn", %{tmp_dir: dir} do
    {_out, 0} = System.cmd("git", ["init", "--quiet", dir], stderr_to_stdout: true)
    File.write!(Path.join(dir, "a.txt"), "one\n")

    assert Checkpoint.before_settle(settle(dir)) == :settle
    File.write!(Path.join(dir, "a.txt"), "two\n")
    assert Checkpoint.before_settle(settle(dir, "t2")) == :settle

    assert {:ok, [%{turn_id: "t2"}, %{turn_id: "t1", ref: ref}]} =
             Helyx.Checkpoint.list(dir, "s1", hold: false)

    assert ref == "refs/helyx/checkpoints/s1/t1"
  end

  test "a steered turn captures its checkpoint under last_user_id", %{tmp_dir: dir} do
    {_out, 0} = System.cmd("git", ["init", "--quiet", dir], stderr_to_stdout: true)
    File.write!(Path.join(dir, "a.txt"), "steered\n")

    assert Checkpoint.before_settle(Map.put(settle(dir, "u1"), :last_user_id, "u2")) == :settle

    assert {:ok, [%{turn_id: "u2"}]} = Helyx.Checkpoint.list(dir, "s1", hold: false)
  end

  test "a folder that is not a git work tree, a missing one, and no cwd only settle" do
    # The tmp_dir sits inside this repository, so the plain folder lives outside it.
    plain = Path.join(System.tmp_dir!(), "helyx-plain-#{System.unique_integer([:positive])}")
    File.mkdir_p!(plain)
    on_exit(fn -> File.rm_rf(plain) end)

    assert Checkpoint.before_settle(settle(plain)) == :settle
    assert Checkpoint.before_settle(settle(Path.join(plain, "missing"))) == :settle
    assert Checkpoint.before_settle(settle(nil)) == :settle
    assert Checkpoint.before_settle(%{session_id: "s1", turn_id: "t1"}) == :settle
    assert File.ls!(plain) == []
  end

  test "Core takes it as a hook plugin" do
    core = :"checkpoint_hook_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Helyx.Provider.Fake, Checkpoint]})
    assert Checkpoint in Helyx.Core.plugins(core, Helyx.Hook)
  end

  test "prunes older checkpoints beyond :max_checkpoints after capture", %{tmp_dir: dir} do
    {_out, 0} = System.cmd("git", ["init", "--quiet", dir], stderr_to_stdout: true)

    for id <- ["t1", "t2", "t3", "t4", "t5"] do
      File.write!(Path.join(dir, "a.txt"), "#{id}\n")
      assert Checkpoint.before_settle(settle(dir, id), max_checkpoints: 3) == :settle
    end

    assert {:ok, kept} = Helyx.Checkpoint.list(dir, "s1", hold: false)
    assert Enum.map(kept, & &1.turn_id) == ["t5", "t4", "t3"]

    # nil or :infinity disables pruning.
    for {id, max} <- [{"t6", nil}, {"t7", :infinity}] do
      File.write!(Path.join(dir, "a.txt"), "#{id}\n")
      assert Checkpoint.before_settle(settle(dir, id), max_checkpoints: max) == :settle
    end

    assert {:ok, all} = Helyx.Checkpoint.list(dir, "s1", hold: false)
    assert Enum.map(all, & &1.turn_id) == ["t7", "t6", "t5", "t4", "t3"]
  end
end
