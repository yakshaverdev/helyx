defmodule Helyx.Hook.Checkpoint do
  @moduledoc """
  Captures a turn checkpoint (`Helyx.Checkpoint`) of the session's folder
  when a turn ends `done` (`before_settle`), so a client can list, diff, and
  restore the work tree of each turn (`checkpoints.*` on the wire). It
  always settles: a folder that is not in a git work tree, and a capture
  that fails, change nothing.
  """

  @behaviour Helyx.Hook

  @impl true
  def limit(_point), do: 60_000

  @impl true
  def before_settle(%{cwd: cwd, session_id: session_id, turn_id: turn_id} = settle)
      when is_binary(cwd) do
    checkpoint_id = Map.get(settle, :last_user_id) || turn_id
    _ = Helyx.Checkpoint.capture(cwd, session_id, checkpoint_id, hold: false)
    :settle
  end

  def before_settle(_settle), do: :settle
end
