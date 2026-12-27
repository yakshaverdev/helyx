defmodule Helyx.ModelContext.Product do
  @moduledoc """
  Model context wrapper for Helyx products (#1169, #1009).

  Delegates base prompt construction to `Helyx.ModelContext.Builder` and reads
  static product metadata from Core's `:product_tool` plugin config:

    * `:supervisor` - `Helyx.ProductSupervisor` name or pid (for safe-mode checks)
    * `:app` - optional OTP application atom (or string) of the product
    * `:name` - optional display name fallback when manifest is absent/unreadable
    * `:source_dir` - optional path to the product source checkout
    * `:manifest_path` - optional explicit path to `priv/helyx_manifest.json`
    * `:base_prompt` - optional custom system persona overriding the neutral default

  In both `:full` and `:safe` modes, when product metadata is configured, injects
  a compact, prompt-cache-stable `## Product` section naming the app, its bounded
  descriptive intent, its source checkout / reload availability, and a pointer to
  `product` (`action: "guide"` and `action: "status"`). Identity facts come from
  static config and manifest only (never blocking on `ProductSupervisor.status/1`),
  and malformed or missing manifests degrade safely without raising.

  When `ProductSupervisor` is in `:safe` mode, also injects a runtime status
  section into `context.system` AND as an ephemeral (id-less) user message before
  the trailing user prompt so harness providers that ignore `context.system`
  observe safe-mode recovery instructions without persisting them to the transcript.
  """

  @behaviour Helyx.ModelContext

  alias Helyx.ModelContext.Builder
  alias Helyx.ProductSupervisor
  alias Helyx.Tool.Product, as: ProductTool

  @status_timeout_ms 200
  @max_value_bytes 2_000
  @max_manifest_bytes 16_384
  @max_name_bytes 120
  @max_intent_bytes 300
  @max_path_bytes 1_024

  @impl true
  def build(context, opts) do
    cfg = product_config(opts)
    identity = product_identity(cfg)
    product_section = format_product_section(identity)
    runtime_status = runtime_status_section(opts, cfg)

    base_prompt =
      Keyword.get(opts, :base_prompt) ||
        Keyword.get(cfg, :base_prompt) ||
        default_product_prompt(identity)

    combined_base =
      [base_prompt, product_section, runtime_status]
      |> Enum.reject(&(is_nil(&1) or &1 == ""))
      |> Enum.join("\n\n")

    default_opts = Keyword.put(opts, :base_prompt, combined_base)
    built = Builder.build(context, default_opts)
    %{built | messages: prepend_runtime_status(built.messages, runtime_status)}
  end

  @impl true
  def user_text(text, opts), do: Builder.user_text(text, opts)

  defp default_product_prompt(%{display_name: name}) when is_binary(name) and name != "" do
    "You are the built-in agent for #{name} (built on Helyx). Work with the tools provided."
  end

  defp default_product_prompt(_), do: Builder.default_base_prompt()

  defp product_identity(cfg) do
    app = Keyword.get(cfg, :app)
    name_opt = Keyword.get(cfg, :name)
    source_dir = Keyword.get(cfg, :source_dir)
    has_identity = not is_nil(app) or is_binary(name_opt) or is_binary(source_dir)

    if has_identity do
      manifest = read_manifest(cfg, app)
      app_str = normalize_app(app)

      display_name =
        first_present([
          manifest["name"],
          name_opt,
          if(app_str, do: humanize_app(app_str))
        ])
        |> sanitize_line(@max_name_bytes)

      intent =
        manifest["intent"]
        |> sanitize_line(@max_intent_bytes)

      %{
        app: sanitize_line(app_str, @max_name_bytes),
        display_name: display_name,
        intent: intent,
        source_dir: sanitize_line(source_dir, @max_path_bytes)
      }
    else
      nil
    end
  end

  defp format_product_section(nil), do: nil

  defp format_product_section(identity) do
    topics = ProductTool.guide_topics() |> Enum.map_join(" | ", &inspect/1)

    app_line =
      case {identity.display_name, identity.app} do
        {name, app} when is_binary(name) and is_binary(app) -> "App: #{name} (#{app})"
        {name, _} when is_binary(name) -> "App: #{name}"
        {_, app} when is_binary(app) -> "App: #{app}"
        _ -> nil
      end

    intent_line =
      if is_binary(identity.intent) do
        "Intent (descriptive): #{identity.intent}"
      end

    source_line =
      if is_binary(identity.source_dir) do
        "Source checkout: #{identity.source_dir} " <>
          "(check `can_reload` via `product` `status`; client UI changes require rebuilding clients)"
      else
        "Source checkout: not configured (check `product` `status` for `source_dir` and `can_reload`)"
      end

    guide_line =
      "Before modifying product code, call `product` (`action: \"guide\"`, `topic`: #{topics}) " <>
        "and `product` (`action: \"status\"`)."

    ["## Product", app_line, intent_line, source_line, guide_line]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp runtime_status_section(opts, cfg) do
    with sup when not is_nil(sup) <- supervisor(opts, cfg),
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
        "Do not call `product` `restart_full` or `reload` unless the user asks to exit safe mode."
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

  defp product_config(opts) do
    case Helyx.PluginConfig.get(Keyword.get(opts, :core), :product_tool) do
      cfg when is_list(cfg) -> if Keyword.keyword?(cfg), do: cfg, else: []
      _ -> []
    end
  end

  defp supervisor(opts, cfg) do
    Keyword.get(opts, :supervisor) || Keyword.get(cfg, :supervisor)
  end

  defp read_manifest(cfg, app) do
    path = resolve_manifest_path(cfg, app)

    with true <- is_binary(path),
         {:ok, raw} <- Helyx.Text.read_file(path, @max_manifest_bytes),
         {:ok, decoded} when is_map(decoded) <- decode_json_safely(raw) do
      decoded
    else
      _ -> %{}
    end
  end

  defp resolve_manifest_path(cfg, app) do
    case Keyword.get(cfg, :manifest_path) do
      path when is_binary(path) and path != "" ->
        path

      _ ->
        if is_atom(app) and not is_nil(app) do
          try do
            Application.app_dir(app, "priv/helyx_manifest.json")
          rescue
            _ -> nil
          end
        else
          nil
        end
    end
  end

  defp decode_json_safely(raw) do
    Helyx.JSON.decode(raw)
  rescue
    _ -> :error
  end

  defp normalize_app(app) when is_atom(app) and not is_nil(app), do: Atom.to_string(app)
  defp normalize_app(app) when is_binary(app) and app != "", do: app
  defp normalize_app(_), do: nil

  defp humanize_app(app) do
    app
    |> String.split("_", trim: true)
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp first_present(values) do
    Enum.find(values, fn v -> is_binary(v) and String.trim(v) != "" end)
  end

  defp sanitize_line(value, max_bytes) when is_binary(value) do
    trimmed =
      value
      |> Helyx.Text.cap(max_bytes, :head)
      |> then(&Regex.replace(~r/\R+/u, &1, " "))
      |> String.trim()

    if trimmed == "", do: nil, else: trimmed
  end

  defp sanitize_line(_, _max_bytes), do: nil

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
