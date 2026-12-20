defmodule Helyx.Hook.Checkpoint do
  @default_max_checkpoints 50

  @moduledoc """
  Captures a turn checkpoint (`Helyx.Checkpoint`) of the session's folder
  when a turn ends `done` (`before_settle`), so a client can list, diff, and
  restore the work tree of each turn (`checkpoints.*` on the wire). It
  always settles: a folder that is not in a git work tree, and a capture
  that fails, change nothing.

  After capturing a checkpoint, older checkpoints for the session are pruned
  to keep at most `:max_checkpoints` (configured via
  `Application.get_env(:helyx_plugins, :checkpoint_hook, [])`, default
  #{@default_max_checkpoints}; set `:max_checkpoints` to `nil` or `:infinity`
  to disable pruning).
  """

  @behaviour Helyx.Hook

  @impl true
  def limit(_point), do: 60_000

  @impl true
  def before_settle(settle), do: before_settle(settle, env())

  @doc false
  def before_settle(%{cwd: cwd, session_id: session_id, turn_id: turn_id} = settle, opts)
      when is_binary(cwd) and is_list(opts) do
    checkpoint_id = Map.get(settle, :last_user_id) || turn_id

    case Helyx.Checkpoint.capture(cwd, session_id, checkpoint_id, hold: false) do
      {:ok, _} -> maybe_prune(cwd, session_id, max_checkpoints(opts))
      {:error, _} -> :ok
    end

    :settle
  end

  def before_settle(_settle, _opts), do: :settle

  defp maybe_prune(cwd, session_id, max) when is_integer(max) and max >= 0 do
    _ = Helyx.Checkpoint.prune(cwd, session_id, keep: max, hold: false)
    :ok
  end

  defp maybe_prune(_cwd, _session_id, _max), do: :ok

  defp env, do: Application.get_env(:helyx_plugins, :checkpoint_hook, [])

  defp max_checkpoints(opts) do
    if Keyword.keyword?(opts) do
      Keyword.get(opts, :max_checkpoints, @default_max_checkpoints)
    else
      @default_max_checkpoints
    end
  end
end
