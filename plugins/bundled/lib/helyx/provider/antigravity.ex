defmodule Helyx.Provider.Antigravity do
  @moduledoc """
  A connected harness control-plane adapter (ADR 0007, ADR 0016) that drives
  the Antigravity agent over the Agent Client Protocol (ACP v1): JSON-RPC
  lines on stdio (`docs/research/agent-client-protocols.md`). The model ref
  is `antigravity/<model>`; the `:program` option names the executable
  (default `antigravity`).

  One program serves the session's provider process and runs its own native
  tools. `initialize` and `session/new` (or `session/load` of a stored id)
  run at init; a turn is one `session/prompt`, its `session/update`
  notifications stream the reply, and an interrupt is `session/cancel`.

  ACP has no sandbox or approval policy, so the permission mode decides how
  Helyx answers `session/request_permission`: `:supervised` asks the session
  for every request, `:auto_accept_edits` allows reads and edits and asks for
  the rest, and `:auto` and `:full_access` allow all. Plan mode selects the
  agent's `plan` session mode when it offers one. A running transport gives
  the program the `/mcp` server of the Helyx tools as an HTTP `mcpServers`
  entry with a bearer header.
  """

  @behaviour Helyx.Provider

  alias Helyx.HarnessIO
  alias Helyx.HarnessIO.ACP

  @program "antigravity"
  @args ~w(acp)

  @impl true
  def id, do: "antigravity"

  @impl true
  defdelegate release(handles, mode, deadline), to: HarnessIO

  @doc false
  def status, do: HarnessIO.status(@program, nil)

  @impl true
  def init(_model, tools, opts), do: ACP.init(id(), @program, @args, tools, opts)

  @impl true
  defdelegate request(request, from, state), to: ACP

  @impl true
  defdelegate info(message, state), to: ACP
end
