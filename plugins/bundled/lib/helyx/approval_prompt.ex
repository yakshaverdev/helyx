defmodule Helyx.ApprovalPrompt do
  @moduledoc false

  # Shared `approval` UI block builder and answer decoder used by bundled hooks
  # (`Helyx.Hook.Approval`, `Helyx.Hook.PathBoundary`).

  @max_name_bytes 256
  @max_arguments_bytes 16_384

  @no_client "no user can approve the call in this run: no client that can answer is " <>
               "attached, as in a print run or the session of a sub-agent; try another way"

  def max_name_bytes, do: @max_name_bytes
  def max_arguments_bytes, do: @max_arguments_bytes

  def name(%{tool: tool, provider: nil}), do: tool
  def name(%{tool: tool, provider: provider}), do: "#{tool} of #{provider}"

  def asked({:ok, answer}) when answer == %{"decision" => "allow"},
    do: {:allow, "the user allowed the call"}

  def asked({:ok, answer}) when answer == %{"decision" => "allow_session"},
    do: {:allow, "the user allowed the call for this session"}

  def asked({:ok, answer}) when answer == %{"decision" => "deny"},
    do: {:deny, "the user denied the call"}

  def asked({:ok, _other}), do: {:deny, "the answer of the client was not an allow or a deny"}
  def asked({:error, :no_client}), do: {:deny, @no_client}
  def asked({:error, :not_running}), do: {:deny, "the call no longer runs"}

  def request(call, opts \\ [])

  def request(%{tool: tool, provider: provider, arguments: arguments}, opts) do
    {tool, tool_cut?} = cut(tool, @max_name_bytes)
    {provider, provider_cut?} = cut(provider, @max_name_bytes)
    {json, json_cut?} = cut(JSON.encode!(arguments), @max_arguments_bytes)
    {text, text_cut?} = build_text(tool, provider, Keyword.get(opts, :reason))

    block = %{
      "kind" => "approval",
      "text" => text,
      "tool" => tool,
      "provider" => provider,
      "arguments" => json
    }

    if tool_cut? or provider_cut? or json_cut? or text_cut?,
      do: Map.put(block, "cut", true),
      else: block
  end

  defp build_text(tool, provider, nil),
    do: {"allow #{name(%{tool: tool, provider: provider})}?", false}

  defp build_text(tool, provider, reason) when is_binary(reason) do
    {bounded, cut?} = cut(reason, @max_name_bytes)
    {"allow #{name(%{tool: tool, provider: provider})} (#{bounded})?", cut?}
  end

  defp cut(nil, _max), do: {nil, false}
  defp cut(text, max) when byte_size(text) <= max, do: {text, false}
  defp cut(text, max), do: {Helyx.Text.cap(text, max, :head), true}
end
