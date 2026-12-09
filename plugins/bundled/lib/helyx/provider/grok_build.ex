defmodule Helyx.Provider.GrokBuild do
  @moduledoc """
  A connected harness control-plane adapter (ADR 0007, ADR 0016) that drives
  the Grok Build CLI as an Agent Client Protocol (ACP v1) agent:
  `grok agent stdio`, JSON-RPC lines on stdio. The model ref is
  `grok-build/<model>`; the `:program` option names the executable (default
  `grok`).

  The protocol is the one of `Helyx.Provider.Antigravity`: Grok Build runs
  its own native tools, a running transport gives it the `/mcp` server of
  the Helyx tools, the permission mode decides how Helyx answers its
  permission requests, and plan mode selects its `plan` session mode when it
  offers one.
  """

  @behaviour Helyx.Provider

  alias Helyx.HarnessIO
  alias Helyx.HarnessIO.ACP

  @program "grok"
  @args ~w(--no-auto-update agent stdio)

  @impl true
  def id, do: "grok-build"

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
