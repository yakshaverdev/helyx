defmodule Helyx.Coordinator do
  @moduledoc false

  alias Helyx.{Session, Worktree}

  @max_id_bytes 64
  @mode_keys [:model, :model_context, :tools]

  def setup do
    context = Helyx.Tool.context()

    with {:ok, hub} <- hub(context.core),
         {:ok, token} <- turn_token(Map.get(context, :grants, [])),
         {:ok, %{user: user, token: token}} <- owner(hub, context.session_id, token) do
      {:ok, %{context: context, hub: hub, user: user, token: token, core: context.core}}
    end
  end

  defp turn_token([]), do: {:ok, nil}
  defp turn_token([token]) when is_binary(token), do: {:ok, token}
  defp turn_token([:provider]), do: {:error, "provider-origin turns have no user grant"}

  defp turn_token(_multiple),
    do: {:error, "this turn combines multiple tokens, so coordinator tools cannot run"}

  def hub(core) do
    case Helyx.PluginConfig.get(core, :coordinator_hubs, %{}) do
      %{^core => hub} when is_atom(hub) or is_pid(hub) -> {:ok, hub}
      %{^core => {:via, mod, _name} = hub} when is_atom(mod) -> {:ok, hub}
      _ -> {:error, "no Hub serves this server, so the coordinator tools cannot run"}
    end
  end

  defp owner(hub, session_id, token) do
    case actor_auth(hub, session_id, token) do
      {:ok, auth} ->
        {:ok, auth}

      {:error, :session_not_found} ->
        {:error, "this session acts for no user: start or resume it through the Hub"}

      {:error, reason} ->
        {:error, "the user of this session is not known: " <> text(reason)}
    end
  end

  defp actor_auth(hub, session_id, token) do
    Helyx.Hub.call(hub, {:actor_auth, session_id, token})
  catch
    :exit, _reason -> {:error, :timeout}
  end

  def mode(name, core \\ nil) do
    core = core || Helyx.PluginConfig.current_core()
    modes = Helyx.PluginConfig.get(core, :coordinator_modes, %{})

    case modes do
      %{^name => opts} ->
        if mode?(opts), do: {:ok, opts}, else: {:error, "the mode #{name} is not set up right"}

      %{} ->
        {:error, "no mode #{name}; the modes are: " <> Enum.join(mode_names(core), ", ")}

      _ ->
        {:error, "the modes are not set up right"}
    end
  end

  def mode_names(core \\ nil) do
    core = core || Helyx.PluginConfig.current_core()

    case Helyx.PluginConfig.get(core, :coordinator_modes, %{}) do
      %{} = modes -> modes |> Map.keys() |> Enum.filter(&is_binary/1) |> Enum.sort()
      _ -> []
    end
  end

  defp mode?(opts) do
    Keyword.keyword?(opts) and Keyword.keys(opts) -- @mode_keys == [] and
      text_or_nil?(opts[:model]) and is_atom(opts[:model_context]) and tools?(opts[:tools])
  end

  defp text_or_nil?(value), do: is_nil(value) or is_binary(value)
  defp tools?(tools), do: is_nil(tools) or (is_list(tools) and Enum.all?(tools, &is_binary/1))

  def id?(id), do: is_binary(id) and byte_size(id) in 1..@max_id_bytes

  def optional_folder(nil), do: :ok
  def optional_folder(folder), do: folder(folder)

  def folder(folder) do
    if is_binary(folder) and Path.type(folder) == :absolute and File.dir?(folder),
      do: :ok,
      else: {:error, "the folder must be the absolute path of a folder that exists"}
  end

  def prepare_start(env, folder, mode_opts, opts \\ []) do
    wt_opts = Keyword.put_new(opts, :core, Map.get(env, :core))

    with {:ok, worktree} <- create_worktree(opts[:worktree], folder, wt_opts) do
      cwd = if worktree, do: Worktree.cwd(worktree), else: folder
      model = opts[:model] || mode_opts[:model] || env.context.model

      tools =
        case {Map.get(env.context, :tools_restricted?, false), mode_opts[:tools]} do
          {true, nil} -> Map.get(env.context, :tools, [])
          {true, mode_tools} -> Enum.filter(mode_tools, &(&1 in Map.get(env.context, :tools, [])))
          {false, mode_tools} -> mode_tools
        end

      start_opts =
        [
          cwd: cwd,
          model: model,
          model_context: mode_opts[:model_context],
          tools: tools,
          permission_mode: Map.get(env.context, :permission_mode, :full_access),
          interaction_mode: Map.get(env.context, :interaction_mode, :default),
          thread_of: env.context.session_id
        ]
        |> maybe_put(:max_output_tokens, Map.get(env.context, :max_output_tokens))
        |> maybe_put(:providers, Map.get(env.context, :providers))

      {:ok, %{cwd: cwd, model: model, start_opts: start_opts, worktree: worktree}}
    end
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp create_worktree(nil, _folder, _opts), do: {:ok, nil}
  defp create_worktree(_worktree, nil, _opts), do: {:error, "worktree requires a folder"}

  defp create_worktree(worktree, folder, opts),
    do:
      Worktree.create(
        folder,
        worktree["branch"],
        worktree["base"],
        Keyword.take(opts, [:hold, :core])
      )

  def start_session(env, start_opts) do
    start_opts = maybe_put(start_opts, :token, Map.get(env, :token))

    case Helyx.Hub.start_session(env.hub, env.user, start_opts) do
      {:ok, session} -> {:ok, session}
      {:error, reason} -> {:error, "the session did not start: " <> text(reason)}
    end
  end

  def worktree_error(prefix, text, nil), do: prefix <> text

  def worktree_error(prefix, text, worktree) do
    prefix <>
      text <> "; the worktree #{worktree.path} on the branch #{worktree.branch} stays"
  end

  def session(env, id), do: %Session{id: id, core: env.core}

  def origin(env),
    do: [
      origin: %{
        kind: :product,
        id: Helyx.Sessions.child_id(env.context.session_id, env.context.call_id)
      }
    ]

  def send_opts(env, opts \\ []) do
    origin(env)
    |> maybe_put(:grant, Map.get(env, :token))
    |> maybe_put(:limits, if(opts[:limits], do: work_limits(env)))
  end

  def work_limits(%{context: ctx}) do
    [
      permission_mode: Map.get(ctx, :permission_mode, :full_access),
      interaction_mode: Map.get(ctx, :interaction_mode, :default)
    ]
    |> maybe_put(:max_output_tokens, Map.get(ctx, :max_output_tokens))
    |> maybe_put(:providers, Map.get(ctx, :providers))
    |> maybe_put(
      :tools,
      if(Map.get(ctx, :tools_restricted?, false), do: Map.get(ctx, :tools, []))
    )
  end

  def text(:limits_exceeded),
    do: "the target session allows more than this session may grant"

  def text(:too_many_sessions),
    do: "you run as many sessions as you may; wait for one to end or stop one"

  def text(:too_many_records), do: "you hold as many session records as you may"

  def text(:session_not_found),
    do: "no such session runs, or you may not reach it; a session that stopped must be resumed"

  def text(:forbidden), do: "you may read this session but not write to it"
  def text(:unknown_user), do: "your user no longer exists"
  def text(:busy), do: "the Hub is busy; try again later"
  def text(:timeout), do: "the Hub did not answer in time; try again"
  def text(:failed), do: "the Hub failed"
  def text(:text_too_large), do: "the text is too large"
  def text(:invalid_utf8), do: "the text is not valid UTF-8"
  def text(:queue_full), do: "the queue of the session is full; wait for its turn to end"
  def text(:turn_running), do: "a turn runs; use steer or follow_up, or wait for its end"
  def text(:invalid_cwd), do: "the folder is not valid"
  def text(:too_many_schedules), do: "the session holds as many schedules as it may"

  def text(:too_many_event_subscriptions),
    do: "the session or you hold as many event subscriptions as you may"

  def text(:unknown_subscription), do: "no such event subscription of yours"
  def text(:bad_params), do: "a value is out of its range"
  def text(reason), do: Helyx.Reason.text(reason)

  @budget_bytes Helyx.Message.max_result_bytes() - 5_536
  def lines(items, line_fun, more_text) do
    {shown, _bytes} =
      Enum.reduce_while(items, {[], 0}, fn item, {lines, bytes} ->
        line = line_fun.(item)
        bytes = bytes + byte_size(line) + 1

        if bytes > @budget_bytes,
          do: {:halt, {lines, bytes}},
          else: {:cont, {[line | lines], bytes}}
      end)

    body = shown |> Enum.reverse() |> Enum.join("\n")

    case length(items) - length(shown) do
      0 -> body
      rest -> body <> "\n#{rest} more not shown; " <> more_text
    end
  end

  def excerpt(text, bytes) do
    cut = Helyx.Text.cap(text, bytes, :head)
    note = if cut == text, do: "", else: " (cut, #{byte_size(text)} bytes)"
    inspect(cut, binaries: :as_strings) <> note
  end
end
