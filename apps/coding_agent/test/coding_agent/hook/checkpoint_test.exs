defmodule CodingAgent.Hook.CheckpointTest do
  # The checkpoint hook: a settle in a git work tree captures the turn, and
  # every other settle changes nothing and still settles.
  use ExUnit.Case, async: true

  alias CodingAgent.Checkpoint
  alias CodingAgent.Hook.Checkpoint, as: Hook

  @moduletag :tmp_dir
  @moduletag :integration

  defp settle(cwd, turn_id \\ "t1", session_id \\ "s1"),
    do: %{session_id: session_id, turn_id: turn_id, stop_reason: :stop, cwd: cwd}

  test "captures turns, honors last_user_id, and prunes beyond :max_checkpoints",
       %{tmp_dir: dir} do
    {_out, 0} = System.cmd("git", ["init", "--quiet", dir], stderr_to_stdout: true)

    # Default 1-arity before_settle captures consecutive turns.
    for {id, body} <- [{"t1", "one\n"}, {"t2", "two\n"}] do
      File.write!(Path.join(dir, "a.txt"), body)
      assert Hook.before_settle(settle(dir, id)) == :settle
    end

    assert {:ok, [%{turn_id: "t2"}, %{turn_id: "t1", ref: "refs/helyx/checkpoints/s1/t1"}]} =
             Checkpoint.list(dir, "s1", hold: false)

    # A steered turn captures under last_user_id instead of turn_id.
    File.write!(Path.join(dir, "a.txt"), "steered\n")
    assert Hook.before_settle(Map.put(settle(dir, "u1", "s2"), :last_user_id, "u2")) == :settle
    assert {:ok, [%{turn_id: "u2"}]} = Checkpoint.list(dir, "s2", hold: false)

    # :max_checkpoints prunes older turns; nil and :infinity disable pruning.
    for id <- ~w(t1 t2 t3 t4 t5) do
      File.write!(Path.join(dir, "a.txt"), "#{id}\n")
      assert Hook.before_settle(settle(dir, id, "s3"), max_checkpoints: 3) == :settle
    end

    assert {:ok, pruned} = Checkpoint.list(dir, "s3", hold: false)
    assert Enum.map(pruned, & &1.turn_id) == ~w(t5 t4 t3)

    for {id, max} <- [{"t6", nil}, {"t7", :infinity}] do
      File.write!(Path.join(dir, "a.txt"), "#{id}\n")
      assert Hook.before_settle(settle(dir, id, "s3"), max_checkpoints: max) == :settle
    end

    assert {:ok, all} = Checkpoint.list(dir, "s3", hold: false)
    assert Enum.map(all, & &1.turn_id) == ~w(t7 t6 t5 t4 t3)
  end

  test "settles unchanged outside git work trees and registers as a Core hook" do
    # tmp_dir sits inside this repository, so the plain folder lives outside it.
    plain = Path.join(System.tmp_dir!(), "helyx-plain-#{System.unique_integer([:positive])}")
    File.mkdir_p!(plain)
    on_exit(fn -> File.rm_rf!(plain) end)

    for cwd <- [plain, Path.join(plain, "missing"), nil],
        do: assert(Hook.before_settle(settle(cwd)) == :settle)

    assert Hook.before_settle(%{session_id: "s1", turn_id: "t1"}) == :settle
    assert File.ls!(plain) == []

    core = :"checkpoint_hook_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Helyx.Provider.Fake, Hook]})
    assert Hook in Helyx.Core.plugins(core, Helyx.Hook)
  end
end
