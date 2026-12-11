defmodule Helyx.Provider.Codex.State do
  @moduledoc false
  @enforce_keys [:exe, :model, :cwd]
  defstruct [
    :exe,
    :model,
    :cwd,
    :resume,
    :thread,
    :interrupt,
    :trust,
    :effort,
    fresh?: false,
    plan?: false,
    args: [],
    mcp: %{},
    persist?: true,
    phase: :idle,
    due: %{},
    next_id: 1,
    out: [],
    items: %Helyx.Provider.Codex.Items{},
    agents: %{},
    asked: %{},
    approvals: %{},
    stream: %Helyx.HarnessIO.Stream{}
  ]

  def turn_id(%__MODULE__{phase: :idle}), do: nil
  def turn_id(%__MODULE__{phase: {:opening, id, _from, _prompt, _history}}), do: id
  def turn_id(%__MODULE__{phase: {:injecting, id, _from, _prompt}}), do: id
  def turn_id(%__MODULE__{phase: {:starting, id, _from}}), do: id
  def turn_id(%__MODULE__{phase: {:running, id, _turn, _mode}}), do: id
  def turn_id(%__MODULE__{phase: {:compacting, id, _from}}), do: id

  def from(%__MODULE__{phase: {:opening, _id, from, _prompt, _history}}), do: from
  def from(%__MODULE__{phase: {:injecting, _id, from, _prompt}}), do: from
  def from(%__MODULE__{phase: {:starting, _id, from}}), do: from
  def from(%__MODULE__{phase: {:compacting, _id, from}}), do: from
  def from(%__MODULE__{}), do: nil

  def clear_from(%__MODULE__{phase: {:opening, id, _from, prompt, history}} = state),
    do: %{state | phase: {:opening, id, nil, prompt, history}}

  def clear_from(%__MODULE__{phase: {:injecting, id, _from, prompt}} = state),
    do: %{state | phase: {:injecting, id, nil, prompt}}

  def clear_from(%__MODULE__{phase: {:starting, id, _from}} = state),
    do: %{state | phase: {:starting, id, nil}}

  def clear_from(%__MODULE__{phase: {:compacting, id, _from}} = state),
    do: %{state | phase: {:compacting, id, nil}}

  def program(%__MODULE__{phase: {:running, _id, turn, _mode}}), do: turn
  def program(%__MODULE__{}), do: nil

  def compaction?(%__MODULE__{phase: {:compacting, _id, _from}}), do: true
  def compaction?(%__MODULE__{phase: {:running, _id, _turn, :compact}}), do: true
  def compaction?(%__MODULE__{}), do: false
end
