defmodule Helyx.Provider.ClaudeCode.State do
  @moduledoc false
  @enforce_keys [:exe, :model, :cwd]
  defstruct [
    :core,
    :exe,
    :model,
    :cwd,
    :resume,
    :session_id,
    turn: %Helyx.Provider.ClaudeCode.Turn{},
    tasks: [],
    flags: [],
    permission: :full_access,
    approvals: %{},
    mcp: %{},
    meter: %Helyx.Provider.ClaudeCode.Meter{},
    init?: false,
    sent?: false,
    notified?: false,
    persist?: true,
    stream: %Helyx.HarnessIO.Stream{}
  ]
end
