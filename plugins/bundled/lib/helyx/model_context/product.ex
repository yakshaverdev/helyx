defmodule Helyx.ModelContext.Product do
  @moduledoc """
  Model context wrapper that injects `Helyx.ProductSupervisor` safe-mode status
  and last error into the model context so the embedded agent immediately sees
  product crashes or reload errors and can repair and reload (#1169).

  Delegates base prompt construction to `Helyx.ModelContext.Default`. Resolves
  the supervisor from `opts[:supervisor]` or Core's `:product_tool` plugin
  config (`[supervisor: sup]`).

  When the supervisor is in `:safe` mode, injects a concise runtime status
  section into `context.system` AND as an ephemeral (id-less) user message
  before the trailing user prompt so harness providers that ignore
  `context.system` also observe it without persisting it to the transcript.
  """

  @behaviour Helyx.ModelContext

  alias Helyx.ModelContext.Builder
  alias Helyx.ProductSupervisor

  @status_timeout_ms 200
  @max_value_bytes 2_000

  @impl true
  def build(context, opts) do
    runtime_status = runtime_status_section(opts)

    default_opts =
      if runtime_status do
        base =
          [Keyword.get(opts, :base_prompt, Builder.default_base_prompt()), runtime_status]
          |> Enum.reject(&(is_nil(&1) or &1 == ""))
          |> Enum.join("\n\n")

        Keyword.put(opts, :base_prompt, base)
      else
        opts
      end

    built = Builder.build(context, default_opts)
    %{built | messages: prepend_runtime_status(built.messages, runtime_status)}
  end

  @impl true
  def user_text(text, opts), do: Builder.user_text(text, opts)

  defp runtime_status_section(opts) do
    with sup when not is_nil(sup) <- supervisor(opts),
         %{mode: :safe, last_error: last_error} <- fetch_status(sup) do
      format_safe_mode_status(last_error)
    else
      _other -> nil
    end
  end

  defp format_safe_mode_status(last_error) when last_error in [nil, "manual"] do
    Enum.join(
      [
        "## Product runtime status",
        "Mode: safe (entered manually; product plugins and children are stopped; bare server and chat remain active)",
        "Do not call `product` `restart_full` unless the user asks to exit safe mode."
      ],
      "\n"
    )
  end

  defp format_safe_mode_status(last_error) do
    sanitized =
      last_error
      |> ProductSupervisor.format_error()
      |> Helyx.Text.cap(@max_value_bytes, :head)

    Enum.join(
      [
        "## Product runtime status",
        "Mode: safe (product plugins and children are stopped; bare server and chat remain active)",
        "Last error: " <> sanitized,
        "Inspect and fix the failing product code, then call the `product` tool " <>
          ~s|(`action: "reload"` or `action: "restart_full"`) to restore full mode.|
      ],
      "\n"
    )
  end

  defp prepend_runtime_status(messages, nil), do: messages
  defp prepend_runtime_status([], _status), do: []

  defp prepend_runtime_status(messages, status) do
    case Enum.reverse(messages) do
      [%Helyx.Message{role: :user} | _] = reversed ->
        {trailing_rev, before_rev} = Enum.split_while(reversed, &(&1.role == :user))
        Enum.reverse(before_rev) ++ [Helyx.Message.user(status) | Enum.reverse(trailing_rev)]

      _other ->
        messages
    end
  end

  defp supervisor(opts) do
    case Keyword.get(opts, :supervisor) do
      nil ->
        env = Helyx.PluginConfig.get(Keyword.get(opts, :core), :product_tool)
        if Keyword.keyword?(env), do: Keyword.get(env, :supervisor), else: nil

      sup ->
        sup
    end
  end

  defp fetch_status(sup) when is_atom(sup) do
    if Process.whereis(sup), do: do_fetch_status(sup), else: nil
  end

  defp fetch_status(sup), do: do_fetch_status(sup)

  defp do_fetch_status(sup) do
    ProductSupervisor.status(sup, @status_timeout_ms)
  catch
    :exit, _reason -> nil
  end
end
