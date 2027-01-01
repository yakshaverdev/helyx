defmodule Helyx.Tool.Codemode do
  @moduledoc """
  Runs a short async JavaScript script in an isolated QuickJS-ng subprocess with
  `call(name, args)`, `tools.<name>(args)`, `search(query, limit)`, `describe(name)`,
  and `text(value)` bridged to nested Helyx tool calls.

  Configure via Core's `plugin_config:` key `:codemode`:
  - `:allow` — `nil` (default: all live tools except exclusions), or a list of tool
    names, `{:group, name}`, or `:mcp`
  - `:exclude` — extra tool names to exclude
  - `:max_calls` (default `64`), `:max_data_writes` (default `5`),
    `:max_in_flight` (default `8`), `:max_discovery_calls` (default `64`),
    `:max_aggregate_bytes` (default `4_194_304`)
  - `:cpu_ms` (default `2_000`), `:wall_ms` (default `60_000`),
    `:heap_bytes` (default `67_108_864`)
  - `:sandbox` — `:auto` (default), `:required`, or `:off`
  """

  @behaviour Helyx.Tool

  import Bitwise

  alias Helyx.{PluginConfig, Sandbox, UIBlocks, Watchdog}
  alias Helyx.Tool.{Args, ToolSearch}

  @max_code_bytes 14_000
  @max_frame_bytes 2 * 1_048_576
  @max_pending_arg_bytes 2 * 1_048_576
  @max_query_bytes 512
  @max_in_flight_cap 24
  @start_ms 5_000
  @default_max_calls 64
  @default_max_data_writes 5
  @default_max_in_flight 8
  @default_max_discovery_calls 64
  @default_max_aggregate_bytes 4 * 1_048_576
  @default_cpu_ms 2_000
  @default_wall_ms 60_000
  @default_heap_bytes 64 * 1_048_576
  @keep_env ~w(PATH LANG LC_ALL LC_CTYPE)

  @config_keys [
    :allow,
    :exclude,
    :max_calls,
    :max_data_writes,
    :max_in_flight,
    :max_discovery_calls,
    :max_aggregate_bytes,
    :cpu_ms,
    :wall_ms,
    :heap_bytes,
    :sandbox
  ]

  @default_exclude MapSet.new([
                     "codemode",
                     "tool_search",
                     "question",
                     "request_secret",
                     "skill",
                     "todo",
                     "agent",
                     "render_html",
                     "product",
                     "session_delegate",
                     "session_create",
                     "session_wait",
                     "session_send",
                     "schedule",
                     "schedule_delete",
                     "subscription_delete"
                   ])

  @impl true
  def name, do: "codemode"

  @impl true
  def description do
    "Run an async JavaScript body in an isolated QuickJS sandbox to compose multiple tools, " <>
      "filter/join large results, or paginate APIs without loading intermediate payloads into context. " <>
      "Available globals: `await call(name, args)`, `await tools.<name>(args)`, `await search(query, limit?)`, " <>
      "`await describe(name)`, `text(val)`, `console.log(...)`. Return a JSON-serializable value or emit with `text()`. " <>
      "Tools with an output schema resolve to parsed JSON; others resolve to text strings. " <>
      "Batch SQLite writes into a single statement rather than looping `data_write`."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "code" => %{
          "type" => "string",
          "minLength" => 1,
          "maxLength" => @max_code_bytes,
          "description" => "Async JavaScript function body using call/tools/search/describe/text."
        }
      },
      "required" => ["code"],
      "additionalProperties" => false
    }
  end

  @impl true
  def check do
    with :ok <- Watchdog.check(),
         {:ok, _path} <- executable() do
      :ok
    end
  end

  @impl true
  def release(handles, mode, deadline), do: Watchdog.Group.release(handles, mode, deadline)

  @doc false
  def executable do
    path = Application.app_dir(:helyx_plugins, "priv/helyx_quickjs")

    case File.stat(path) do
      {:ok, %{type: :regular, mode: mode}} when band(mode, 0o111) != 0 ->
        {:ok, path}

      _other ->
        {:error, "helyx_quickjs executable not found at #{path}"}
    end
  end

  @impl true
  def run(args, _cwd) do
    ctx = Helyx.Tool.context()

    with {:ok, %{"code" => code}} <- Args.check(args, parameters()),
         {:ok, cfg} <- load_config(ctx.core),
         {:ok, exe} <- executable() do
      catalog = Helyx.Tool.catalog()
      permitted = permit_catalog(catalog, cfg)
      execute_script(code, exe, cfg, permitted)
    end
  end

  defp load_config(core) do
    case PluginConfig.get(core, :codemode) do
      nil -> {:ok, default_config()}
      opts when is_list(opts) -> parse_config(opts)
      _other -> {:error, "codemode config must be a keyword list"}
    end
  end

  defp default_config do
    %{
      allow: nil,
      exclude: @default_exclude,
      max_calls: @default_max_calls,
      max_data_writes: @default_max_data_writes,
      max_in_flight: @default_max_in_flight,
      max_discovery_calls: @default_max_discovery_calls,
      max_aggregate_bytes: @default_max_aggregate_bytes,
      cpu_ms: @default_cpu_ms,
      wall_ms: @default_wall_ms,
      heap_bytes: @default_heap_bytes,
      sandbox: :auto
    }
  end

  defp parse_config(opts) do
    cond do
      not Keyword.keyword?(opts) ->
        {:error, "codemode config must be a keyword list"}

      duplicate_keys?(opts) ->
        {:error, "codemode config must not contain duplicate keys"}

      true ->
        Enum.reduce_while(opts, {:ok, default_config()}, &apply_config_opt/2)
    end
  end

  defp duplicate_keys?(opts) do
    keys = Keyword.keys(opts)
    length(keys) != length(Enum.uniq(keys))
  end

  defp apply_config_opt({key, val}, {:ok, cfg}) when key in @config_keys do
    case validate_opt(key, val) do
      {:ok, parsed} -> {:cont, {:ok, Map.put(cfg, key, parsed)}}
      {:error, reason} -> {:halt, {:error, "invalid codemode config #{inspect(key)}: #{reason}"}}
    end
  end

  defp apply_config_opt({key, _val}, _acc),
    do: {:halt, {:error, "unknown codemode config key #{inspect(key)}"}}

  defp validate_opt(:allow, nil), do: {:ok, nil}

  defp validate_opt(:allow, list) when is_list(list) do
    if Enum.all?(list, &valid_allow_item?/1),
      do: {:ok, list},
      else: {:error, "expected list of tool names, {:group, name}, or :mcp"}
  end

  defp validate_opt(:allow, _other),
    do: {:error, "expected nil or list of tool names, {:group, name}, or :mcp"}

  defp validate_opt(:exclude, list) when is_list(list) do
    if Enum.all?(list, &is_binary/1),
      do: {:ok, MapSet.union(@default_exclude, MapSet.new(list))},
      else: {:error, "expected list of tool name strings"}
  end

  defp validate_opt(:exclude, _other), do: {:error, "expected list of tool name strings"}

  defp validate_opt(:sandbox, mode) when mode in [:auto, :required, :off], do: {:ok, mode}
  defp validate_opt(:sandbox, _other), do: {:error, "expected :auto, :required, or :off"}

  defp validate_opt(:max_in_flight, n)
       when is_integer(n) and n > 0 and n <= @max_in_flight_cap,
       do: {:ok, n}

  defp validate_opt(:max_in_flight, _other),
    do: {:error, "expected an integer in 1..#{@max_in_flight_cap}"}

  defp validate_opt(_limit_key, n) when is_integer(n) and n > 0, do: {:ok, n}
  defp validate_opt(_limit_key, _other), do: {:error, "expected a positive integer"}

  defp valid_allow_item?(:mcp), do: true
  defp valid_allow_item?({:group, g}) when is_binary(g), do: true
  defp valid_allow_item?(name) when is_binary(name), do: true
  defp valid_allow_item?(_other), do: false

  defp permit_catalog(catalog, cfg) do
    entries =
      Enum.filter(catalog.entries, fn entry ->
        not MapSet.member?(cfg.exclude, entry.name) and allowed?(entry, cfg.allow)
      end)

    %{
      entries: entries,
      by_name: Map.new(entries, &{&1.name, &1}),
      pending: catalog.pending
    }
  end

  defp allowed?(_entry, nil), do: true

  defp allowed?(entry, allow) when is_list(allow) do
    Enum.any?(allow, fn
      :mcp -> Map.get(entry, :source) == Helyx.Tool.MCP
      {:group, group} -> entry.group == group
      name when is_binary(name) -> entry.name == name
    end)
  end

  defp execute_script(code, exe, cfg, permitted) do
    argv = [
      exe,
      "--cpu-ms",
      Integer.to_string(cfg.cpu_ms),
      "--heap-bytes",
      Integer.to_string(cfg.heap_bytes)
    ]

    with {:ok, wrapped} <- Sandbox.wrap_confined(argv, cfg.sandbox) do
      unset = System.get_env() |> Map.keys() |> Enum.reject(&(&1 in @keep_env))
      start_deadline = now() + @start_ms
      cwd = System.tmp_dir() || "/tmp"

      case Watchdog.start(wrapped, cwd, :open, unset: unset, deadline: start_deadline) do
        {:error, reason} ->
          {:error, "codemode failed to start runtime: #{reason}"}

        {:started, port, pre, _handles} ->
          started_ms = now()

          state = %{
            port: port,
            buf: pre,
            cfg: cfg,
            permitted: permitted,
            started_ms: started_ms,
            wall_remaining_ms: cfg.wall_ms,
            wall_started_ms: started_ms,
            in_flight: %{},
            pending_calls: :queue.new(),
            pending_bytes: 0,
            total_calls: 0,
            discovery_calls: 0,
            data_writes: 0,
            aggregate_bytes: 0,
            last_stderr: nil,
            trace: []
          }

          try do
            :ok = send_frame(port, %{"code" => code})
            drain_pre_and_loop(state)
          after
            Watchdog.close(port)
          end
      end
    end
  end

  defp drain_pre_and_loop(state) do
    case handle_frames(state) do
      {:done, result} -> result
      {:continue, state} -> loop(state)
    end
  end

  defp loop(state) do
    case next_timeout(state) do
      0 ->
        finish_error(state, "codemode exceeded wall-time limit of #{state.cfg.wall_ms} ms")

      timeout ->
        await_event(state, timeout)
    end
  end

  defp await_event(state, timeout) do
    port = state.port

    receive do
      {^port, {:data, chunk}} ->
        handle_port_data(advance_wall(state), chunk)

      {^port, {:exit_status, status}} ->
        detail = if state.last_stderr, do: ": #{state.last_stderr}", else: ""
        finish_error(state, "codemode runtime exited unexpectedly (status #{status})#{detail}")

      {ref, nested_result} when is_map_key(state.in_flight, ref) ->
        case handle_nested_reply(state, ref, nested_result) do
          {:done, result} -> result
          {:continue, next} -> loop(next)
        end
    after
      timeout ->
        finish_error(state, "codemode exceeded wall-time limit of #{state.cfg.wall_ms} ms")
    end
  end

  defp handle_port_data(state, chunk) do
    buf = state.buf <> chunk

    case handle_frames(%{state | buf: buf}) do
      {:done, result} ->
        result

      {:continue, next} ->
        if byte_size(next.buf) > @max_frame_bytes do
          finish_error(next, "codemode runtime exceeded frame size limit")
        else
          loop(next)
        end
    end
  end

  # Pause the script's wall-clock budget while any nested call is in flight (e.g. awaiting approval).
  defp next_timeout(%{in_flight: in_flight}) when map_size(in_flight) > 0, do: :infinity

  defp next_timeout(%{wall_remaining_ms: rem, wall_started_ms: started}) do
    max(rem - (now() - started), 0)
  end

  defp advance_wall(%{in_flight: in_flight} = state) when map_size(in_flight) > 0, do: state

  defp advance_wall(%{wall_remaining_ms: rem, wall_started_ms: started} = state) do
    t = now()
    %{state | wall_remaining_ms: max(rem - (t - started), 0), wall_started_ms: t}
  end

  defp wall_expired?(state), do: next_timeout(state) == 0

  defp handle_frames(state) do
    if wall_expired?(state) do
      {:done, finish_error(state, "codemode exceeded wall-time limit of #{state.cfg.wall_ms} ms")}
    else
      split_and_dispatch(state)
    end
  end

  defp split_and_dispatch(state) do
    case String.split(state.buf, "\n", parts: 2) do
      [line, rest] ->
        dispatch_next_line(line, %{state | buf: rest})

      [_incomplete] ->
        {:continue, state}
    end
  end

  defp dispatch_next_line(line, state) do
    if byte_size(line) > @max_frame_bytes + 1 do
      {:done, finish_error(state, "codemode runtime exceeded frame size limit")}
    else
      case dispatch_line(line, state) do
        {:done, _} = done -> done
        {:continue, next} -> handle_frames(advance_wall(next))
      end
    end
  end

  defp dispatch_line(<<0x1E, json::binary>>, state) do
    case Helyx.JSON.decode(json) do
      {:ok, %{} = frame} -> handle_frame(frame, byte_size(json), state)
      _other -> {:done, finish_error(state, "codemode runtime sent invalid JSON frame")}
    end
  end

  # Capture non-RS lines (e.g. bwrap/stderr warnings merged by Watchdog) for diagnostics.
  defp dispatch_line(other, state) do
    trimmed = String.trim(other)

    if trimmed == "",
      do: {:continue, state},
      else: {:continue, %{state | last_stderr: Helyx.Text.cap(trimmed, 512, :head)}}
  end

  defp handle_frame(%{"op" => "search", "id" => id} = frame, _frame_bytes, state) do
    if state.discovery_calls >= state.cfg.max_discovery_calls do
      send_error_reply(
        state.port,
        id,
        "codemode reached max discovery calls (#{state.cfg.max_discovery_calls})"
      )

      {:continue, state}
    else
      query =
        frame |> Map.get("query") |> frame_string("") |> Helyx.Text.cap(@max_query_bytes, :head)

      limit = clamp_limit(Map.get(frame, "limit", 10))
      matches = search_entries(state.permitted, query, limit)
      send_reply(state.port, id, true, matches)
      {:continue, %{state | discovery_calls: state.discovery_calls + 1}}
    end
  end

  defp handle_frame(%{"op" => "describe", "id" => id, "name" => name}, _frame_bytes, state)
       when is_binary(name) do
    cond do
      state.discovery_calls >= state.cfg.max_discovery_calls ->
        send_error_reply(
          state.port,
          id,
          "codemode reached max discovery calls (#{state.cfg.max_discovery_calls})"
        )

        {:continue, state}

      is_map_key(state.permitted.by_name, name) ->
        send_reply(state.port, id, true, describe_entry(state.permitted.by_name[name]))
        {:continue, %{state | discovery_calls: state.discovery_calls + 1}}

      true ->
        send_error_reply(state.port, id, unavailable_message(name, state.permitted))
        {:continue, %{state | discovery_calls: state.discovery_calls + 1}}
    end
  end

  defp handle_frame(
         %{"op" => "call", "id" => id, "name" => name, "args" => args},
         frame_bytes,
         state
       )
       when is_binary(name) and is_map(args) do
    case check_call(state, name, frame_bytes) do
      :ok ->
        state =
          state
          |> advance_wall()
          |> enqueue_tool_call(id, name, args, frame_bytes)
          |> dispatch_pending_calls()

        {:continue, state}

      {:error, reason} ->
        send_error_reply(state.port, id, reason)
        {:continue, state}
    end
  end

  defp handle_frame(%{"op" => "call", "id" => id}, _frame_bytes, state) do
    send_error_reply(state.port, id, "call expects a string tool name and object arguments")
    {:continue, state}
  end

  defp handle_frame(%{"op" => "done"} = frame, _frame_bytes, state) do
    {:done, finish_done(state, frame)}
  end

  defp handle_frame(_other, _frame_bytes, state), do: {:continue, state}

  defp check_call(state, name, frame_bytes) do
    cond do
      not is_map_key(state.permitted.by_name, name) ->
        {:error, unavailable_message(name, state.permitted)}

      state.aggregate_bytes > state.cfg.max_aggregate_bytes ->
        {:error, "codemode aggregate tool output exceeded #{state.cfg.max_aggregate_bytes} bytes"}

      state.total_calls >= state.cfg.max_calls ->
        {:error, "codemode reached max tool calls (#{state.cfg.max_calls})"}

      state.pending_bytes + frame_bytes > @max_pending_arg_bytes ->
        {:error, "codemode pending call queue exceeded #{@max_pending_arg_bytes} bytes"}

      name == "data_write" and state.data_writes >= state.cfg.max_data_writes ->
        {:error,
         "codemode reached max data_write calls (#{state.cfg.max_data_writes}); batch writes into one SQL statement"}

      true ->
        :ok
    end
  end

  defp unavailable_message(name, %{pending: []}), do: "tool not available in codemode: #{name}"

  defp unavailable_message(name, %{pending: _pending}),
    do: "tool not available in codemode: #{name} (some tool sources are still starting)"

  defp enqueue_tool_call(state, id, name, args, frame_bytes) do
    data_writes = state.data_writes + if(name == "data_write", do: 1, else: 0)

    %{
      state
      | pending_calls: :queue.in({id, name, args, frame_bytes}, state.pending_calls),
        pending_bytes: state.pending_bytes + frame_bytes,
        total_calls: state.total_calls + 1,
        data_writes: data_writes
    }
  end

  defp dispatch_pending_calls(state) do
    cond do
      state.aggregate_bytes > state.cfg.max_aggregate_bytes ->
        reject_pending_calls(
          state,
          "codemode aggregate tool output exceeded #{state.cfg.max_aggregate_bytes} bytes"
        )

      map_size(state.in_flight) < state.cfg.max_in_flight ->
        dispatch_next_pending(state)

      true ->
        state
    end
  end

  defp dispatch_next_pending(state) do
    case :queue.out(state.pending_calls) do
      {{:value, {id, name, args, frame_bytes}}, rest} ->
        entry = state.permitted.by_name[name]
        ref = Helyx.Tool.start_call(name, args, source: entry.source, group: entry.group)
        in_flight = Map.put(state.in_flight, ref, %{id: id, name: name, started_ms: now()})

        dispatch_pending_calls(%{
          state
          | in_flight: in_flight,
            pending_calls: rest,
            pending_bytes: max(state.pending_bytes - frame_bytes, 0)
        })

      {:empty, _q} ->
        state
    end
  end

  defp reject_pending_calls(state, reason) do
    for {id, _name, _args, _bytes} <- :queue.to_list(state.pending_calls) do
      send_error_reply(state.port, id, reason)
    end

    %{state | pending_calls: :queue.new(), pending_bytes: 0}
  end

  defp handle_nested_reply(state, ref, {:denied, reason}) do
    {%{name: name, started_ms: started_ms}, in_flight} = Map.pop!(state.in_flight, ref)
    ms = max(now() - started_ms, 0)
    trace = [%{name: name, status: :denied, ms: ms} | state.trace]
    state = %{state | in_flight: in_flight, pending_calls: :queue.new(), trace: trace}
    {:done, finish_error(state, "stopped because #{name} was denied: #{reason}")}
  end

  defp handle_nested_reply(state, ref, {:ok, text}) do
    {%{id: id, name: name, started_ms: started_ms}, in_flight} = Map.pop!(state.in_flight, ref)
    ms = max(now() - started_ms, 0)
    bytes = state.aggregate_bytes + byte_size(text)
    trace = [%{name: name, status: :ok, ms: ms} | state.trace]

    state =
      %{state | in_flight: in_flight, aggregate_bytes: bytes, trace: trace}
      |> dispatch_pending_calls()
      |> maybe_resume_wall()

    if bytes > state.cfg.max_aggregate_bytes do
      send_error_reply(
        state.port,
        id,
        "codemode aggregate tool output exceeded #{state.cfg.max_aggregate_bytes} bytes"
      )
    else
      value = decode_for_js(state.permitted.by_name[name], text)
      send_reply(state.port, id, true, value)
    end

    {:continue, state}
  end

  defp handle_nested_reply(state, ref, {:error, text}) do
    {%{id: id, name: name, started_ms: started_ms}, in_flight} = Map.pop!(state.in_flight, ref)
    ms = max(now() - started_ms, 0)
    bytes = state.aggregate_bytes + byte_size(text)
    trace = [%{name: name, status: :error, ms: ms} | state.trace]

    state =
      %{state | in_flight: in_flight, aggregate_bytes: bytes, trace: trace}
      |> dispatch_pending_calls()
      |> maybe_resume_wall()

    reply_text =
      if bytes > state.cfg.max_aggregate_bytes,
        do: "codemode aggregate tool output exceeded #{state.cfg.max_aggregate_bytes} bytes",
        else: text

    send_error_reply(state.port, id, reply_text)
    {:continue, state}
  end

  defp maybe_resume_wall(%{in_flight: in_flight} = state) when map_size(in_flight) == 0,
    do: %{state | wall_started_ms: now()}

  defp maybe_resume_wall(state), do: state

  # Only JSON-decode when the tool explicitly declares an output schema.
  defp decode_for_js(%{output_schema: %{} = _schema}, text) do
    case Helyx.JSON.decode(text) do
      {:ok, decoded} -> decoded
      {:error, _} -> text
    end
  end

  defp decode_for_js(_entry, text), do: text

  defp finish_done(state, %{"ok" => true} = frame) do
    outstanding = map_size(state.in_flight) + :queue.len(state.pending_calls)

    if outstanding > 0 do
      finish_error(state, "script resolved with #{outstanding} unfinished tool call(s)")
    else
      format_ok_result(state, frame)
    end
  end

  defp finish_done(state, frame) do
    output = frame_output_lines(frame)
    error = frame |> Map.get("error") |> frame_string("script failed")
    prefix = if output == [], do: "", else: Enum.join(output, "\n") <> "\n\n"
    finish_error(state, prefix <> error)
  end

  defp format_ok_result(state, frame) do
    lines = frame_output_lines(frame)

    parts =
      if Map.get(frame, "has_value", false) do
        val = Map.get(frame, "value")
        formatted = if is_binary(val), do: val, else: JSON.encode!(val)
        lines ++ [formatted]
      else
        lines
      end

    text =
      case parts do
        [] -> "(no output)"
        list -> Enum.join(list, "\n")
      end

    {:ok, text, [trace_block(state)]}
  end

  defp frame_output_lines(%{"output" => list}) when is_list(list),
    do: Enum.filter(list, &is_binary/1)

  defp frame_output_lines(_frame), do: []

  defp frame_string(val, _fallback) when is_binary(val), do: val
  defp frame_string(_val, fallback), do: fallback

  defp finish_error(state, message) do
    ordered = Enum.reverse(state.trace)
    completed = Enum.filter(ordered, &(&1.status == :ok))
    errored = Enum.filter(ordered, &(&1.status == :error))
    running = state.in_flight |> Map.values() |> Enum.map(&%{name: &1.name})

    notes =
      [
        format_call_note("Completed calls before failure (not undone)", completed),
        format_call_note("Failed calls before failure", errored),
        format_call_note("Stopped while running (may have taken effect)", running)
      ]
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("")

    {:error, message <> notes, [trace_block(state)]}
  end

  defp format_call_note(_label, []), do: ""

  defp format_call_note(label, entries) do
    names =
      entries
      |> Enum.frequencies_by(& &1.name)
      |> Enum.sort()
      |> Enum.map_join(", ", fn {name, n} -> if n == 1, do: name, else: "#{name} x#{n}" end)

    "\n\n#{label}: #{names}"
  end

  defp trace_block(state) do
    duration = max(now() - state.started_ms, 0)
    UIBlocks.code_trace(duration, Enum.reverse(state.trace))
  end

  defp search_entries(permitted, query, limit) do
    matches =
      if String.trim(query) == "" do
        Enum.take(permitted.entries, limit)
      else
        ToolSearch.rank(permitted.entries, query, limit)
      end

    Enum.map(matches, fn entry ->
      %{
        "name" => entry.name,
        "description" => entry.description,
        "group" => entry.group,
        "structured_output" => entry.output_schema != nil
      }
    end)
  end

  defp describe_entry(entry) do
    %{
      "name" => entry.name,
      "description" => entry.description,
      "group" => entry.group,
      "signature" => render_signature(entry),
      "parameters" => entry.parameters,
      "output_schema" => entry.output_schema
    }
  end

  defp render_signature(entry) do
    args_ts = schema_to_ts(entry.parameters)

    ret_ts =
      if is_map(entry.output_schema),
        do: schema_to_ts(entry.output_schema),
        else: "string"

    if js_ident?(entry.name),
      do: "function #{entry.name}(args: #{args_ts}): Promise<#{ret_ts}>;",
      else: "call(#{JSON.encode!(entry.name)}, args: #{args_ts}): Promise<#{ret_ts}>;"
  end

  defp schema_to_ts(%{"enum" => [_ | _] = values}),
    do: Enum.map_join(values, " | ", &JSON.encode!/1)

  defp schema_to_ts(%{"type" => types}) when is_list(types),
    do: Enum.map_join(types, " | ", &primitive_ts/1)

  defp schema_to_ts(%{"type" => "array", "items" => %{} = items}),
    do: "Array<#{schema_to_ts(items)}>"

  defp schema_to_ts(%{"type" => "array"}), do: "unknown[]"

  defp schema_to_ts(%{"type" => "object", "properties" => %{} = props} = schema) do
    required =
      case Map.get(schema, "required") do
        list when is_list(list) -> MapSet.new(list)
        _other -> MapSet.new()
      end

    fields =
      props
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join("; ", fn {key, val} ->
        opt = if MapSet.member?(required, key), do: "", else: "?"
        prop = if js_ident?(key), do: key, else: JSON.encode!(key)
        "#{prop}#{opt}: #{schema_to_ts(val)}"
      end)

    "{ #{fields} }"
  end

  defp schema_to_ts(%{"type" => "object"}), do: "Record<string, unknown>"
  defp schema_to_ts(%{"type" => type}) when is_binary(type), do: primitive_ts(type)
  defp schema_to_ts(_other), do: "unknown"

  defp js_ident?(name) when is_binary(name),
    do: Regex.match?(~r/^[A-Za-z_$][A-Za-z0-9_$]*$/, name)

  defp js_ident?(_other), do: false

  defp primitive_ts("string"), do: "string"
  defp primitive_ts("integer"), do: "number"
  defp primitive_ts("number"), do: "number"
  defp primitive_ts("boolean"), do: "boolean"
  defp primitive_ts("null"), do: "null"
  defp primitive_ts(_other), do: "unknown"

  defp clamp_limit(n) when is_integer(n), do: n |> max(1) |> min(25)
  defp clamp_limit(_other), do: 10

  defp send_reply(port, id, ok?, value) do
    case send_frame(port, %{"op" => "reply", "id" => id, "ok" => ok?, "value" => value}) do
      :ok ->
        :ok

      {:error, :too_large} ->
        send_error_reply(port, id, "tool reply exceeded maximum frame size")
    end
  end

  defp send_error_reply(port, id, message) do
    capped = Helyx.Text.cap(to_string(message), 65_536, :head)
    _ = send_frame(port, %{"op" => "reply", "id" => id, "ok" => false, "error" => capped})
    :ok
  end

  defp send_frame(port, map) do
    encoded = JSON.encode!(map)

    if byte_size(encoded) > @max_frame_bytes do
      {:error, :too_large}
    else
      Watchdog.write(port, encoded <> "\n")
      :ok
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
