defmodule Helyx.Provider.OpenCode do
  @moduledoc """
  A connected harness control-plane adapter (ADR 0007, ADR 0016) that drives
  the unmodified OpenCode program over the Agent Client Protocol: JSON-RPC
  lines of `opencode acp` on stdio (`Helyx.HarnessIO.ACP`). The model ref is
  `opencode/<model>`, where `<model>` is an OpenCode model id such as
  `opencode-go/glm-5.3`. The provider option `:program` names the executable
  (default `"opencode"`).

  One program serves the session's provider process, running OpenCode's own
  native tools, settings, and history. A turn is one `session/prompt`; steers
  are rejected and compaction is unsupported.

  The permission mode merges its `permission` rules into any existing
  `OPENCODE_CONFIG_CONTENT` JSON object (dropping top-level `permissions` and
  per-agent `permission`/`permissions`/`tools` overrides under `agent`,
  `agents`, or `mode` from that env value so it cannot weaken the mode;
  non-JSON or JSONC values fall back to Helyx's permission config):
  `:supervised` asks for every tool, `:auto_accept_edits` allows edits inside
  the project, `:auto` keeps the user's rules and allows what they leave to
  ask, and `:full_access` allows everything. In `:plan` interaction mode,
  non-`:auto` rules also set `"edit" => "deny"` so Helyx's env override cannot
  weaken OpenCode's `plan` agent (this also blocks edits to `~/.opencode/plan/*`).
  Under `:supervised` and `:auto_accept_edits`, any residual
  `session/request_permission` becomes `{:approval, approval_id, call_id}`.
  """

  @behaviour Helyx.Provider

  alias Helyx.HarnessIO
  alias Helyx.HarnessIO.ACP

  @program "opencode"
  @args ["acp"]
  @config_env "OPENCODE_CONFIG_CONTENT"
  @agent_sections ~w(agent agents mode)
  @permission_keys ~w(permission permissions tools)
  @rules %{
    supervised: %{"*" => "ask"},
    auto_accept_edits: %{"*" => "ask", "edit" => "allow"},
    auto: nil,
    full_access: %{"*" => "allow"}
  }

  @impl true
  def id, do: "opencode"

  @impl true
  defdelegate release(handles, mode, deadline), to: HarnessIO

  @doc false
  def status, do: HarnessIO.status(@program, nil)

  def stored_id(session), do: HarnessIO.session_id(session, @args)

  @impl true
  def init(model, tools, opts) do
    permission = Keyword.get(opts, :permission_mode, :full_access)
    plan? = opts[:interaction_mode] == :plan

    with {:ok, opts} <- with_permission_env(opts, permission, plan?) do
      ACP.init(
        id(),
        @program,
        @args,
        tools,
        opts
        |> Keyword.put(:model, model)
        |> Keyword.put(:default_mode, "build")
        |> Keyword.put(:auto_allow_kinds, [])
      )
    end
  end

  @impl true
  defdelegate request(request, from, state), to: ACP

  @impl true
  defdelegate info(message, state), to: ACP

  defp with_permission_env(opts, permission, plan?) do
    case Map.fetch!(@rules, permission) do
      nil ->
        {:ok, opts}

      rules ->
        apply_permission_env(opts, if(plan?, do: Map.put(rules, "edit", "deny"), else: rules))
    end
  end

  defp apply_permission_env(opts, rules) do
    with {:ok, entries} <- HarnessIO.env(opts) do
      env = Map.new(entries)
      existing = Map.get_lazy(env, @config_env, fn -> System.get_env(@config_env) end)
      {:ok, Keyword.put(opts, :env, Map.put(env, @config_env, merge_config(existing, rules)))}
    end
  end

  defp merge_config(raw, rules) do
    raw
    |> decode_config()
    |> Map.delete("permissions")
    |> strip_agent_permissions()
    |> Map.put("permission", rules)
    |> JSON.encode!()
  end

  defp strip_agent_permissions(config) do
    Enum.reduce(@agent_sections, config, fn section, acc ->
      case acc do
        %{^section => %{} = entries} ->
          Map.put(acc, section, Map.new(entries, &clean_agent_entry/1))

        _other ->
          acc
      end
    end)
  end

  defp clean_agent_entry({name, %{} = entry}), do: {name, Map.drop(entry, @permission_keys)}
  defp clean_agent_entry(pair), do: pair

  defp decode_config(raw) when is_binary(raw) do
    case Helyx.JSON.decode(raw) do
      {:ok, %{} = map} -> map
      _other -> %{}
    end
  end

  defp decode_config(_other), do: %{}
end
