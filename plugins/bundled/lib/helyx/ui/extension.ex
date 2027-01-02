defmodule Helyx.UI.Extension do
  @moduledoc """
  WebSocket extension serving cross-platform `Helyx.UI` declarative screens and
  isolated Web Surface screens over `ui.screens`, `ui.render`, `ui.action`,
  `ui.surface`, and `ui.surface_invoke`.

  Register in a product's `wire_extensions/0`:

      {Helyx.UI.Extension,
       title: "Notes",
       workspace: :canvas,
       chat: true,
       screens: [MyApp.Screens.Notes, MyApp.Screens.BoardSurface]}

  `ops/1` is pure and never invokes screen callbacks, so a broken screen module
  never trips `Helyx.ProductSupervisor` into safe mode. Per-screen errors are
  isolated inside `ui.screens`, `ui.render`, and `ui.surface`.
  """

  @behaviour Helyx.Transport.WebSocket.Extension

  alias Helyx.{ProductControl, UI}
  alias Helyx.Transport.WebSocket.{Extension, Ops, ProductExtensions}
  alias Helyx.UI.Schema

  @deadline_ms 15_000
  @surface_deadline_ms 30_000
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
      },
      "ui.surface" => %{
        access: :operator,
        deadline: @surface_deadline_ms,
        params: %{
          "screen" => {:required, &Schema.cast_id/1},
          "have" => {:optional, &Schema.cast_rev/1}
        }
      },
      "ui.surface_invoke" => %{
        access: :operator,
        deadline: @surface_deadline_ms,
        params: %{
          "screen" => {:required, &Schema.cast_id/1},
          "op" => {:required, &Schema.cast_op/1},
          "params" => {:optional, &Schema.cast_surface_params/1}
        }
      }
    }
  end

  @impl true
  def run("ui.screens", _params, env, opts) do
    config = normalize_opts(opts)
    {screens, screen_errors} = collect_screens(config.screens)
    {enriched, surface_errors} = attach_surface_revs(screens, env, config)

    reply = %{
      "version" => UI.version(),
      "title" => config.title,
      "workspace" => config.workspace,
      "chat" => config.chat,
      "screens" => Enum.map(enriched, & &1.meta),
      "errors" => config.errors ++ screen_errors ++ surface_errors
    }

    {:ok, reply}
  end

  def run("ui.render", %{"screen" => screen_id} = params, env, opts) do
    config = normalize_opts(opts)
    render_params = Map.get(params, "params", %{})

    case find_screen(config.screens, screen_id) do
      {:ok, %{meta: %{"renderer" => "web"}}} ->
        {:error, "bad_params", "screen #{inspect(screen_id)} is a web surface; use ui.surface"}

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
      {:ok, %{meta: %{"renderer" => "web"}}} ->
        {:error, "unsupported_action",
         "screen #{inspect(screen_id)} is a web surface; use ui.surface_invoke"}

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

  def run("ui.surface", %{"screen" => screen_id} = params, env, opts) do
    config = normalize_opts(opts)
    have = Map.get(params, "have")

    case find_screen(config.screens, screen_id) do
      {:ok, %{meta: %{"renderer" => "web"} = meta}} ->
        serve_surface(screen_id, meta, have, env, config)

      {:ok, _declarative} ->
        {:error, "bad_params", "screen #{inspect(screen_id)} is not a web surface"}

      :error ->
        {:error, "not_found", "unknown screen #{inspect(screen_id)}"}
    end
  end

  def run("ui.surface_invoke", %{"screen" => screen_id, "op" => target_op} = params, env, opts) do
    config = normalize_opts(opts)
    inner_params = Map.get(params, "params", %{})

    case find_screen(config.screens, screen_id) do
      {:ok, %{meta: %{"renderer" => "web"} = meta}} ->
        invoke_surface_op(screen_id, meta, target_op, inner_params, env)

      {:ok, _declarative} ->
        {:error, "bad_params", "screen #{inspect(screen_id)} is not a web surface"}

      :error ->
        {:error, "not_found", "unknown screen #{inspect(screen_id)}"}
    end
  end

  # -- Web Surface Serving --

  defp attach_surface_revs(screens, env, config) do
    if Enum.any?(screens, &(&1.meta["renderer"] == "web")) do
      summary = fetch_surfaces_summary(env, config)
      build_errors = surface_build_errors(summary)

      enriched =
        Enum.map(screens, fn
          %{meta: %{"renderer" => "web"} = meta} = screen ->
            rev = resolve_surface_rev(summary, meta["id"], meta["entry"])
            clean_meta = meta |> Map.delete("entry") |> Map.put("rev", rev)
            %{screen | meta: clean_meta}

          declarative ->
            declarative
        end)

      {enriched, build_errors}
    else
      {screens, []}
    end
  end

  defp fetch_surfaces_summary(_env, %{surfaces: surfaces}) when is_map(surfaces) do
    sha_map = Map.new(surfaces, fn {k, v} -> {k, Map.get(v, :sha) || Map.get(v, "sha")} end)
    %{mode: :full, status: :ready, surfaces: sha_map, error: nil}
  end

  defp fetch_surfaces_summary(env, _config) do
    ProductControl.web_surfaces(Map.get(env, :core)) ||
      %{mode: :full, status: :none, surfaces: %{}, error: nil}
  end

  defp surface_build_errors(%{error: err}) when is_binary(err) and err != "" do
    [%{"module" => "Helyx.ProductSupervisor.UiBuilder", "error" => err}]
  end

  defp surface_build_errors(_summary), do: []

  defp resolve_surface_rev(%{surfaces: surfaces}, screen_id, entry) when is_map(surfaces) do
    cond do
      is_binary(entry) and entry != "" ->
        Map.get(surfaces, entry)

      rev = Map.get(surfaces, screen_id) ->
        rev

      rev = find_by_entry_prefix(surfaces, "clients/web/#{screen_id}/index.") ->
        rev

      rev = Map.get(surfaces, "default") ->
        rev

      true ->
        find_by_entry_prefix(surfaces, "clients/web/index.")
    end
  end

  defp resolve_surface_rev(_summary, _screen_id, _entry), do: nil

  defp find_by_entry_prefix(surfaces, prefix) do
    Enum.find_value(surfaces, fn {key, value} ->
      if is_binary(key) and String.starts_with?(key, prefix), do: value
    end)
  end

  defp serve_surface(screen_id, meta, have, env, config) do
    screen_id
    |> fetch_surface_bundle(meta["entry"], have, env, config)
    |> format_surface_reply(screen_id, meta)
  end

  defp format_surface_reply(%{mode: :safe, error: err}, _screen_id, _meta) do
    {:error, "unavailable", err || "server is in safe mode"}
  end

  defp format_surface_reply(%{sha: nil, status: :error, error: err}, _screen_id, _meta) do
    {:error, "render_failed", err || "web surface failed to compile"}
  end

  defp format_surface_reply(%{sha: sha, unchanged: true, error: err}, screen_id, meta)
       when is_binary(sha) do
    {:ok, surface_reply_base(screen_id, sha, true, meta, err)}
  end

  defp format_surface_reply(%{sha: sha, js: js, css: css, error: err}, screen_id, meta)
       when is_binary(sha) and is_binary(js) do
    reply =
      screen_id
      |> surface_reply_base(sha, false, meta, err)
      |> Map.put("js", js)
      |> Map.put("css", css || "")

    {:ok, reply}
  end

  defp format_surface_reply(_other, screen_id, _meta) do
    {:error, "not_found", "no compiled web surface bundle for #{inspect(screen_id)}"}
  end

  defp surface_reply_base(screen_id, sha, unchanged?, meta, err) do
    %{
      "version" => UI.version(),
      "screen" => screen_id,
      "rev" => sha,
      "unchanged" => unchanged?,
      "ops" => meta["ops"] || [],
      "topics" => meta["topics"] || []
    }
    |> maybe_put_error(err)
  end

  defp fetch_surface_bundle(screen_id, entry, have, _env, %{surfaces: surfaces})
       when is_map(surfaces) do
    case lookup_inline_surface(surfaces, screen_id, entry) do
      nil -> empty_surface_bundle()
      map -> build_inline_surface_bundle(map, have)
    end
  end

  defp fetch_surface_bundle(screen_id, entry, have, env, _config) do
    ProductControl.web_surface(Map.get(env, :core), screen_id, entry: entry, have: have) ||
      empty_surface_bundle()
  end

  defp lookup_inline_surface(surfaces, screen_id, entry) do
    (is_binary(entry) && Map.get(surfaces, entry)) ||
      Map.get(surfaces, screen_id) ||
      find_by_entry_prefix(surfaces, "clients/web/#{screen_id}/index.") ||
      Map.get(surfaces, "default") ||
      find_by_entry_prefix(surfaces, "clients/web/index.")
  end

  defp build_inline_surface_bundle(map, have) do
    sha = Map.get(map, :sha) || Map.get(map, "sha")
    js = Map.get(map, :js) || Map.get(map, "js")
    css = Map.get(map, :css) || Map.get(map, "css") || ""
    unchanged? = is_binary(have) and have != "" and have == sha

    %{
      mode: :full,
      status: :ready,
      sha: sha,
      unchanged: unchanged?,
      js: if(unchanged?, do: nil, else: js),
      css: if(unchanged?, do: nil, else: css),
      error: nil
    }
  end

  defp empty_surface_bundle do
    %{mode: :full, status: :none, sha: nil, unchanged: false, js: nil, css: nil, error: nil}
  end

  defp maybe_put_error(map, err) when is_binary(err) and err != "", do: Map.put(map, "error", err)
  defp maybe_put_error(map, _err), do: map

  # -- Server-Side Allowlisted Surface Invoke --

  defp invoke_surface_op(screen_id, meta, target_op, inner_params, env) do
    allowed_ops = meta["ops"] || []

    cond do
      not Schema.allowed_surface_op?(target_op) ->
        {:error, "forbidden", "op #{inspect(target_op)} is not permitted for web surfaces"}

      target_op not in allowed_ops ->
        {:error, "forbidden",
         "op #{inspect(target_op)} is not allowlisted for screen #{inspect(screen_id)}"}

      true ->
        execute_allowlisted_op(target_op, inner_params, env)
    end
  end

  defp execute_allowlisted_op(target_op, inner_params, env) do
    core = Map.get(env, :core)
    static_ext = Map.get(env, :extensions, %{ops: %{}})
    authorize = Map.get(env, :authorize, fn _target, _params -> :ok end)

    resolved =
      case Map.fetch(env, :surface_target) do
        {:ok, prebound} -> prebound
        :error -> Extension.resolve_op(%{core: core, extensions: static_ext}, target_op)
      end

    case resolved do
      nil ->
        {:error, "unknown_op", "unknown op #{target_op}"}

      :reloading ->
        {:error, "unavailable", "product is reloading"}

      {:static, spec} ->
        run_resolved_surface_op(core, target_op, inner_params, spec, nil, authorize)

      {:dynamic, gen, spec} ->
        run_resolved_surface_op(core, target_op, inner_params, spec, gen, authorize)
    end
  end

  defp run_resolved_surface_op(core, target_op, inner_params, spec, dynamic_gen, authorize) do
    with {:ok, values} <- Ops.cast_extension_params(core, spec.params, inner_params),
         :ok <- authorize.(spec.access, inner_params),
         :ok <- ensure_dynamic_current(core, dynamic_gen) do
      core
      |> call_surface_extension_op(target_op, values, spec)
      |> normalize_surface_op_result(target_op)
    else
      reason -> normalize_surface_auth_error(reason, target_op)
    end
  end

  defp ensure_dynamic_current(_core, nil), do: :ok

  defp ensure_dynamic_current(core, dynamic_gen) do
    if ProductExtensions.current?(core, dynamic_gen),
      do: :ok,
      else: {:error, "unavailable", "product reloaded or entered safe mode"}
  end

  defp call_surface_extension_op(core, target_op, values, spec) do
    spec.module.run(target_op, values, %{core: core}, spec.opts)
  end

  defp normalize_surface_op_result(:ok, _target_op), do: {:ok, %{}}
  defp normalize_surface_op_result({:ok, %{} = res}, _target_op), do: {:ok, res}

  defp normalize_surface_op_result(:bad_params, target_op),
    do: {:error, "bad_params", "invalid params for #{target_op}"}

  defp normalize_surface_op_result({:error, code, msg}, _target_op)
       when is_binary(code) and is_binary(msg),
       do: {:error, code, msg}

  defp normalize_surface_op_result({:error, code}, target_op) when is_atom(code),
    do: {:error, Atom.to_string(code), "#{target_op} failed"}

  defp normalize_surface_op_result({:error, code}, target_op) when is_binary(code),
    do: {:error, code, "#{target_op} failed"}

  defp normalize_surface_auth_error(:bad_params, target_op),
    do: {:error, "bad_params", "invalid params for #{target_op}"}

  defp normalize_surface_auth_error(:timeout, _target_op),
    do: {:error, "timeout", "authorization timed out"}

  defp normalize_surface_auth_error({:error, code}, target_op) when is_atom(code),
    do: {:error, Atom.to_string(code), "#{target_op} denied"}

  defp normalize_surface_auth_error({:error, code}, target_op) when is_binary(code),
    do: {:error, code, "#{target_op} denied"}

  defp normalize_surface_auth_error({:error, code, msg}, _target_op)
       when is_binary(code) and is_binary(msg),
       do: {:error, code, msg}

  # -- Declarative Action Dispatch --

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

  # -- Config & Screen Discovery --

  defp normalize_opts(opts) when is_list(opts), do: opts |> Map.new() |> normalize_opts()

  defp normalize_opts(opts) when is_map(opts) do
    {workspace, ws_errors} = opt_workspace(opts)
    {screens, screen_errors} = opt_screens(opts)

    %{
      title: opt_title(opts),
      workspace: workspace,
      chat: opt_chat(opts),
      screens: screens,
      surfaces: Map.get(opts, :surfaces),
      errors: ws_errors ++ screen_errors
    }
  end

  defp normalize_opts(_other),
    do: %{title: "Helyx", workspace: "canvas", chat: true, screens: [], surfaces: nil, errors: []}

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

      true ->
        validate_screen_meta(mod)
    end
  end

  defp safe_meta(other), do: {:error, "invalid screen entry #{inspect(other)}"}

  defp validate_screen_meta(mod) do
    case Schema.validate_meta(mod.meta()) do
      {:ok, %{"renderer" => "web"} = meta} ->
        {:ok, meta}

      {:ok, meta} ->
        if function_exported?(mod, :render, 2),
          do: {:ok, meta},
          else: {:error, "screen module #{inspect(mod)} does not export render/2"}

      {:error, _} = err ->
        err
    end
  rescue
    e -> {:error, "meta/0 raised #{Exception.format(:error, e)}"}
  catch
    kind, reason -> {:error, "meta/0 failed (#{kind}): #{inspect(reason)}"}
  end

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
