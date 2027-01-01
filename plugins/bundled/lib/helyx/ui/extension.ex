defmodule Helyx.UI.Extension do
  @moduledoc """
  WebSocket extension serving declarative `Helyx.UI` screens over `ui.screens`,
  `ui.render`, and `ui.action`.

  Register in a product's `wire_extensions/0`:

      {Helyx.UI.Extension,
       title: "Notes",
       workspace: :canvas,
       chat: true,
       screens: [MyApp.Screens.Notes, MyApp.Screens.NoteDetail]}

  `ops/1` is pure and never invokes screen callbacks, so a broken screen module
  never trips `Helyx.ProductSupervisor` into safe mode. Per-screen errors are
  isolated inside `ui.screens` and `ui.render`.
  """

  @behaviour Helyx.Transport.WebSocket.Extension

  alias Helyx.UI
  alias Helyx.UI.Schema

  @deadline_ms 15_000
  @max_screens UI.bound("max_screens")

  @impl true
  def id, do: "ui"

  @impl true
  def ops(_opts) do
    %{
      "ui.screens" => %{
        access: :operator,
        deadline: @deadline_ms,
        params: %{}
      },
      "ui.render" => %{
        access: :operator,
        deadline: @deadline_ms,
        params: %{
          "screen" => {:required, &Schema.cast_id/1},
          "params" => {:optional, &Schema.cast_params/1}
        }
      },
      "ui.action" => %{
        access: :operator,
        deadline: @deadline_ms,
        params: %{
          "screen" => {:required, &Schema.cast_id/1},
          "action" => {:required, &Schema.cast_id/1},
          "params" => {:optional, &Schema.cast_params/1},
          "request_id" => {:optional, &Schema.cast_request_id/1}
        }
      }
    }
  end

  @impl true
  def run("ui.screens", _params, _env, opts) do
    config = normalize_opts(opts)
    {screens, screen_errors} = collect_screens(config.screens)

    reply = %{
      "version" => UI.version(),
      "title" => config.title,
      "workspace" => config.workspace,
      "chat" => config.chat,
      "screens" => Enum.map(screens, & &1.meta),
      "errors" => config.errors ++ screen_errors
    }

    {:ok, reply}
  end

  def run("ui.render", %{"screen" => screen_id} = params, env, opts) do
    config = normalize_opts(opts)
    render_params = Map.get(params, "params", %{})

    case find_screen(config.screens, screen_id) do
      {:ok, %{module: mod, meta: meta}} ->
        with {:ok, raw_tree} <- safe_render(mod, render_params, env),
             {:ok, tree} <- Schema.validate_tree(raw_tree) do
          {:ok,
           %{
             "version" => UI.version(),
             "screen" => screen_id,
             "topics" => meta["topics"],
             "tree" => tree
           }}
        else
          {:error, :payload_too_large, msg} -> {:error, "payload_too_large", msg}
          {:error, :invalid_ui, msg} -> {:error, "invalid_ui", msg}
          {:error, :render_failed, msg} -> {:error, "render_failed", msg}
        end

      :error ->
        {:error, "not_found", "unknown screen #{inspect(screen_id)}"}
    end
  end

  def run("ui.action", %{"screen" => screen_id, "action" => action_name} = params, env, opts) do
    config = normalize_opts(opts)
    action_params = Map.get(params, "params", %{})
    request_id = Map.get(params, "request_id")

    case find_screen(config.screens, screen_id) do
      {:ok, %{module: mod}} ->
        dispatch_action(
          mod,
          screen_id,
          action_name,
          action_params,
          Map.put(env, :request_id, request_id)
        )

      :error ->
        {:error, "not_found", "unknown screen #{inspect(screen_id)}"}
    end
  end

  defp dispatch_action(mod, screen_id, action_name, action_params, ctx) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :handle_action, 3) do
      with {:ok, raw_outcome} <- safe_handle_action(mod, action_name, action_params, ctx),
           {:ok, outcome} <- Schema.validate_action_outcome(raw_outcome) do
        {:ok, Map.put(outcome, "version", UI.version())}
      else
        {:error, msg} -> {:error, "action_failed", msg}
        {:error, code, msg} -> {:error, code, msg}
      end
    else
      {:error, "unsupported_action", "screen #{inspect(screen_id)} does not handle actions"}
    end
  end

  defp normalize_opts(opts) when is_list(opts), do: opts |> Map.new() |> normalize_opts()

  defp normalize_opts(opts) when is_map(opts) do
    {workspace, ws_errors} = opt_workspace(opts)
    {screens, screen_errors} = opt_screens(opts)

    %{
      title: opt_title(opts),
      workspace: workspace,
      chat: opt_chat(opts),
      screens: screens,
      errors: ws_errors ++ screen_errors
    }
  end

  defp normalize_opts(_other),
    do: %{title: "Helyx", workspace: "canvas", chat: true, screens: [], errors: []}

  defp opt_title(opts) do
    case Map.get(opts, :title, Map.get(opts, "title")) do
      t when is_binary(t) and byte_size(t) > 0 -> t
      _ -> "Helyx"
    end
  end

  defp opt_workspace(opts) do
    raw = Map.get(opts, :workspace, Map.get(opts, "workspace", :canvas))

    case Schema.validate_workspace(raw) do
      {:ok, ws} -> {ws, []}
      {:error, msg} -> {"canvas", [%{"module" => inspect(__MODULE__), "error" => msg}]}
    end
  end

  defp opt_chat(opts) do
    case Map.get(opts, :chat, Map.get(opts, "chat", true)) do
      b when is_boolean(b) -> b
      _ -> true
    end
  end

  defp opt_screens(opts) do
    case Map.get(opts, :screens, Map.get(opts, "screens", [])) do
      list when is_list(list) and length(list) > @max_screens ->
        dropped = length(list) - @max_screens

        {Enum.take(list, @max_screens),
         [
           %{
             "module" => inspect(__MODULE__),
             "error" => "screens list exceeds maximum of #{@max_screens} (#{dropped} omitted)"
           }
         ]}

      list when is_list(list) ->
        {list, []}

      _ ->
        {[], []}
    end
  end

  defp collect_screens(modules) do
    {valid, errors, _seen} = Enum.reduce(modules, {[], [], MapSet.new()}, &collect_one/2)
    {promote_default(Enum.reverse(valid)), Enum.reverse(errors)}
  end

  defp promote_default(screens) do
    case Enum.find_index(screens, &(not &1.meta["hidden"] and &1.meta["default"] == true)) do
      nil -> screens
      0 -> screens
      idx -> [Enum.at(screens, idx) | List.delete_at(screens, idx)]
    end
  end

  defp collect_one(mod, {ok_acc, err_acc, seen}) do
    case safe_meta(mod) do
      {:ok, meta} -> register_screen(mod, meta, ok_acc, err_acc, seen)
      {:error, msg} -> {ok_acc, [%{"module" => inspect(mod), "error" => msg} | err_acc], seen}
    end
  end

  defp register_screen(mod, %{"id" => id} = meta, ok_acc, err_acc, seen) do
    if MapSet.member?(seen, id) do
      err = %{"module" => inspect(mod), "error" => "duplicate screen id #{inspect(id)}"}
      {ok_acc, [err | err_acc], seen}
    else
      {[%{module: mod, meta: meta} | ok_acc], err_acc, MapSet.put(seen, id)}
    end
  end

  defp find_screen(modules, screen_id) when is_binary(screen_id) do
    Enum.find_value(modules, :error, fn mod ->
      case safe_meta(mod) do
        {:ok, %{"id" => ^screen_id} = meta} -> {:ok, %{module: mod, meta: meta}}
        _ -> nil
      end
    end)
  end

  defp safe_meta(mod) when is_atom(mod) do
    cond do
      not Code.ensure_loaded?(mod) ->
        {:error, "screen module #{inspect(mod)} is not loaded"}

      not function_exported?(mod, :meta, 0) ->
        {:error, "screen module #{inspect(mod)} does not export meta/0"}

      not function_exported?(mod, :render, 2) ->
        {:error, "screen module #{inspect(mod)} does not export render/2"}

      true ->
        try do
          Schema.validate_meta(mod.meta())
        rescue
          e -> {:error, "meta/0 raised #{Exception.format(:error, e)}"}
        catch
          kind, reason -> {:error, "meta/0 failed (#{kind}): #{inspect(reason)}"}
        end
    end
  end

  defp safe_meta(other), do: {:error, "invalid screen entry #{inspect(other)}"}

  defp safe_render(mod, params, env) do
    {:ok, mod.render(params, env)}
  rescue
    e -> {:error, :render_failed, "render/2 raised #{Exception.message(e)}"}
  catch
    kind, reason -> {:error, :render_failed, "render/2 failed (#{kind}): #{inspect(reason)}"}
  end

  defp safe_handle_action(mod, action_name, params, ctx) do
    {:ok, mod.handle_action(action_name, params, ctx)}
  rescue
    e -> {:error, "handle_action/3 raised #{Exception.message(e)}"}
  catch
    kind, reason -> {:error, "handle_action/3 failed (#{kind}): #{inspect(reason)}"}
  end
end
