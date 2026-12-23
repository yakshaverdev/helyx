defmodule Helyx.Provider.ClaudeCode.Program do
  @moduledoc false

  alias Helyx.HarnessIO
  alias Helyx.HarnessIO.Stream
  alias Helyx.Provider.ClaudeCode.State

  @flags ~w(--output-format stream-json --verbose --include-partial-messages --input-format
            stream-json)

  @modes %{
    supervised: "manual",
    auto_accept_edits: "acceptEdits",
    auto: "auto",
    full_access: "bypassPermissions"
  }

  # The modes, the effort, and the `/mcp` grant are not in the stored id, so a change of any resumes.
  def resume(opts, tools) do
    with {:ok, options} <- HarnessIO.options(opts) do
      {flags, options} = launch(opts, tools, options)
      {:ok, [flags: flags] ++ options, HarnessIO.resumable(opts[:resume_id], @flags)}
    end
  end

  def permission(opts), do: Keyword.get(opts, :permission_mode, :full_access)

  defp launch(opts, tools, options) do
    flags = mode_flags(permission(opts), opts[:interaction_mode]) ++ effort_flags(opts[:effort])

    case Helyx.MCPServer.grant(opts[:core], tools) do
      {:ok, url, token} ->
        env = Helyx.MCPServer.token_env()
        header = %{"Authorization" => "Bearer ${#{env}}"}
        server = %{type: "http", url: url, headers: header}
        config = JSON.encode!(%{mcpServers: %{Helyx.MCPServer.server() => server}})
        stream = options[:stream]
        stream = %{stream | env: stream.env ++ [{env, token}]}
        {flags ++ ["--mcp-config=" <> config], Keyword.put(options, :stream, stream)}

      :none ->
        {flags, options}
    end
  end

  # Every mode but full access asks Helyx through `can_use_tool`; a plan of full access may
  # leave plan mode for `bypassPermissions` (`exit_plan_mode/1`).
  def mode_flags(permission, interaction) do
    mode = if interaction == :plan, do: "plan", else: Map.fetch!(@modes, permission)
    ask = if mode == "bypassPermissions", do: [], else: ["--permission-prompt-tool=stdio"]

    skip =
      if mode == "plan" and permission == :full_access,
        do: ["--allow-dangerously-skip-permissions"],
        else: []

    ["--permission-mode=" <> mode | ask] ++ skip
  end

  # The session's reasoning effort; without one, `claude` keeps its own default.
  def effort_flags(nil), do: []
  def effort_flags(effort), do: ["--effort=" <> effort]

  # The mode that an approved `ExitPlanMode` sets for the rest of the program.
  def exit_plan_mode(permission), do: Map.fetch!(@modes, permission)

  def stored_id(id), do: HarnessIO.session_id(id, @flags)

  def resume_events(%State{persist?: false}, _turn_id, _cut), do: []

  def resume_events(state, turn_id, cut),
    do: [{:event, turn_id, {:resume_id, stored_id(state.session_id), cut}}]

  def ensure(%State{stream: %Stream{port: port}} = state) when port != nil, do: state
  def ensure(%State{stream: %Stream{port: nil}} = state), do: start(state)

  def replace(state, fields) do
    if state.stream.port, do: HarnessIO.stop(state)

    keep = [
      core: state.core,
      exe: state.exe,
      model: state.model,
      cwd: state.cwd,
      persist?: state.persist?,
      flags: state.flags,
      permission: state.permission,
      stream: %Stream{handles: state.stream.handles, env: state.stream.env}
    ]

    struct!(State, Keyword.merge(keep, fields))
  end

  # Use `=` flag syntax so values starting with `-` are not parsed as options.
  def start(state) do
    id = state.resume || uuid()
    session = if state.resume, do: "--resume=" <> id, else: "--session-id=" <> id
    persist = if state.persist?, do: [], else: ["--no-session-persistence"]
    flags = @flags ++ state.flags ++ persist ++ ["--model=" <> state.model, session]
    HarnessIO.launch(state.exe, flags, state.cwd, %{state | session_id: id})
  end

  def uuid do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)
    hex = Base.encode16(<<a::48, 4::4, b::12, 2::2, c::62>>, case: :lower)
    <<p1::binary-8, p2::binary-4, p3::binary-4, p4::binary-4, p5::binary-12>> = hex
    Enum.join([p1, p2, p3, p4, p5], "-")
  end
end
