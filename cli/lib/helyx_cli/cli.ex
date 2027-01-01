defmodule HelyxCLI.CLI do
  @moduledoc """
  Entrypoint for the standalone `helyx` escript.

  Supports `helyx new`, `--version`, and `--help` with zero runtime dependencies
  on Helyx Code, while preserving Helyx Code invocations through `helyx-code-cli`
  when installed.
  """

  alias HelyxCLI.{Catalog, CodeBridge, ControlClient, Dev, MCP, Scaffold, Wizard}

  @usage """
  helyx #{Catalog.generator_version()} — create and manage Helyx products

  Usage:
    helyx new [name] [options]
    helyx dev [--public] [--public-address HOST:PORT] [--public-port PORT] [--no-desktop] [--dir DIR] [--data-dir DIR]
    helyx status [--product NAME | --data-dir DIR] [--json]
    helyx reload [--scope all|server|ui] [--product NAME | --data-dir DIR] [--json]
    helyx safe-mode <enter|exit> [--product NAME | --data-dir DIR] [--json]
    helyx guide <topic|Helyx.Module> [--product NAME | --data-dir DIR]
    helyx ops [--product NAME | --data-dir DIR] [--json]
    helyx op <name> [json_params] [--product NAME | --data-dir DIR] [--json]
    helyx mcp [--product NAME | --data-dir DIR]
    helyx --version
    helyx --help

  Options for `helyx new`:
    --dir DIR              Target directory (default: ./<name>)
    --platforms LIST       Comma-separated platforms: server,desktop,mobile (default: server,desktop,mobile)
    --plugins LIST         Comma-separated starter plugins (default: starter set)
    --intent TEXT          Optional one-sentence description of what the app is for
    --helyx-ref REF        Pin a git tag or commit SHA on yakshaverdev/helyx (default: branch master)
    --helyx-path DIR       Use a local Helyx checkout instead of GitHub dependencies
    --no-db                Skip default product SQLite DB (`Helyx.DB.Server`, `data_query`, `data_write`)
    --custom-ui            Also generate custom Desktop TSX and Mobile RN client templates
    --no-interactive       Skip interactive wizard prompts
  """

  @doc "Escript entrypoint."
  @spec main([String.t()]) :: no_return()
  def main(argv) do
    _ = :io.setopts(:standard_io, encoding: :unicode)
    _ = :io.setopts(:standard_error, encoding: :unicode)
    System.halt(run(argv))
  end

  @doc "Runs the CLI and returns an exit code (`0` on success, `1` on error)."
  @spec run([String.t()], keyword()) :: non_neg_integer()
  def run(argv, opts \\ []) do
    write = Keyword.get(opts, :write, &IO.puts/1)
    write_err = Keyword.get(opts, :write_err, &IO.puts(:stderr, &1))

    if warning = CodeBridge.legacy_launcher_warning(opts) do
      write_err.(warning)
    end

    dispatch(argv, opts, write, write_err)
  end

  defp dispatch(["--version"], _opts, write, _write_err) do
    write.("helyx_cli #{Catalog.generator_version()}")
    0
  end

  defp dispatch(["-v"], opts, write, write_err),
    do: dispatch(["--version"], opts, write, write_err)

  defp dispatch(["--help"], _opts, write, _write_err) do
    write.(String.trim_trailing(@usage))
    0
  end

  defp dispatch(["-h"], opts, write, write_err), do: dispatch(["--help"], opts, write, write_err)

  defp dispatch(["help"], opts, write, write_err),
    do: dispatch(["--help"], opts, write, write_err)

  defp dispatch(["new" | rest], opts, write, write_err) do
    run_new(rest, opts, write, write_err)
  end

  defp dispatch(["dev" | rest], opts, _write, _write_err) do
    Dev.run(rest, opts)
  end

  defp dispatch(["status" | rest], opts, write, write_err) do
    run_control("status", rest, opts, write, write_err)
  end

  defp dispatch(["reload" | rest], opts, write, write_err) do
    run_reload(rest, opts, write, write_err)
  end

  defp dispatch(["safe-mode" | rest], opts, write, write_err) do
    run_safe_mode(rest, opts, write, write_err)
  end

  defp dispatch(["guide" | rest], opts, write, write_err) do
    run_guide(rest, opts, write, write_err)
  end

  defp dispatch(["ops" | rest], opts, write, write_err) do
    run_control("ops", rest, opts, write, write_err)
  end

  defp dispatch(["op" | rest], opts, write, write_err) do
    run_op(rest, opts, write, write_err)
  end

  defp dispatch(["mcp" | rest], opts, _write, write_err) do
    run_mcp(rest, opts, write_err)
  end

  defp dispatch([], opts, write, _write_err) do
    case CodeBridge.find_code_cli(opts) do
      nil ->
        write.(String.trim_trailing(@usage))
        0

      code_cli ->
        CodeBridge.delegate(code_cli, [], opts)
    end
  end

  defp dispatch(argv, opts, _write, write_err) do
    if CodeBridge.code_invocation?(argv, opts) do
      case CodeBridge.find_code_cli(opts) do
        nil ->
          write_err.(CodeBridge.install_hint(argv))
          1

        code_cli ->
          CodeBridge.delegate(code_cli, argv, opts)
      end
    else
      write_err.("Unknown command: #{Enum.join(argv, " ")}\n\n#{String.trim_trailing(@usage)}")
      1
    end
  end

  defp run_new(argv, opts, write, write_err) do
    if "--help" in argv or "-h" in argv do
      write.(String.trim_trailing(@usage))
      0
    else
      case parse_new_args(argv) do
        {:ok, parsed} ->
          execute_new(parsed, opts, write, write_err)

        {:error, reason} ->
          write_err.("error: #{reason}")
          1
      end
    end
  end

  defp execute_new(parsed, opts, write, write_err) do
    with {:ok, answers} <- resolve_answers(parsed, opts),
         detected <- Catalog.detect_provider(opts),
         model <- detected_model(detected),
         {:ok, result} <-
           Scaffold.generate(answers.name,
             dir: parsed.dir,
             platforms: answers.platforms,
             plugins: parsed.plugins,
             intent: answers.intent,
             helyx_path: parsed.helyx_path,
             helyx_ref: parsed.helyx_ref,
             db: not parsed.no_db,
             custom_ui: parsed.custom_ui,
             model: model
           ) do
      print_success(result, detected, write)
      0
    else
      {:error, reason} ->
        write_err.("error: #{reason}")
        1
    end
  end

  defp resolve_answers(parsed, opts) do
    if use_wizard?(parsed, opts) do
      Wizard.collect(
        parsed.name,
        Keyword.merge(opts, platforms: parsed.platforms, intent: parsed.intent)
      )
    else
      non_interactive_answers(parsed)
    end
  end

  defp use_wizard?(parsed, opts) do
    interactive? =
      Keyword.get(opts, :interactive?, interactive_tty?()) and not parsed.no_interactive

    missing_inputs? =
      is_nil(parsed.name) or
        (is_nil(parsed.platforms) and is_nil(parsed.intent) and is_nil(parsed.plugins))

    interactive? and missing_inputs?
  end

  defp non_interactive_answers(%{name: nil}),
    do: {:error, "missing app name (usage: helyx new <name>)"}

  defp non_interactive_answers(parsed),
    do: {:ok, %{name: parsed.name, platforms: parsed.platforms, intent: parsed.intent || ""}}

  defp detected_model(%{model: model}), do: model
  defp detected_model(nil), do: "fake/echo"

  defp parse_new_args(argv) do
    strict = [
      dir: :string,
      platforms: :string,
      plugins: :string,
      intent: :string,
      helyx_path: :string,
      helyx_ref: :string,
      no_db: :boolean,
      custom_ui: :boolean,
      no_interactive: :boolean
    ]

    case OptionParser.parse(argv, strict: strict) do
      {flags, [], []} ->
        {:ok, build_parsed(nil, flags)}

      {flags, [name], []} ->
        {:ok, build_parsed(name, flags)}

      {_flags, [_name | extra], []} ->
        {:error, "unexpected extra arguments: #{Enum.join(extra, " ")}"}

      {_flags, _pos, invalid} ->
        bad = Enum.map_join(invalid, ", ", fn {k, _} -> k end)
        {:error, "unknown or invalid option(s): #{bad}"}
    end
  end

  defp build_parsed(name, flags) do
    %{
      name: name,
      dir: Keyword.get(flags, :dir),
      platforms: Keyword.get(flags, :platforms),
      plugins: Keyword.get(flags, :plugins),
      intent: Keyword.get(flags, :intent),
      helyx_path: Keyword.get(flags, :helyx_path),
      helyx_ref: Keyword.get(flags, :helyx_ref),
      no_db: Keyword.get(flags, :no_db, false),
      custom_ui: Keyword.get(flags, :custom_ui, false),
      no_interactive: Keyword.get(flags, :no_interactive, false)
    }
  end

  defp run_reload(argv, opts, write, write_err) do
    with {:ok, flags, []} <- parse_control_args(argv, allow_json: true, allow_scope: true),
         {:ok, action, params} <- build_reload_request(Keyword.get(flags, :scope)),
         {:ok, result} <- ControlClient.call(action, params, merge_control_opts(opts, flags)) do
      format_control_output("reload", result, Keyword.get(flags, :json, false), write)
      0
    else
      {:ok, _flags, extra} ->
        write_err.("error: unexpected arguments: #{Enum.join(extra, " ")}")
        1

      {:error, reason} ->
        write_err.("error: #{reason}")
        1
    end
  end

  # Use the unscoped `"reload"` action for default/"all" so older servers work
  # identically, and `"reload_scoped"` for `"server"`/`"ui"` so older servers
  # reject the request instead of silently performing a full server restart.
  defp build_reload_request(nil), do: {:ok, "reload", %{}}
  defp build_reload_request("all"), do: {:ok, "reload", %{}}

  defp build_reload_request(scope) when scope in ["server", "ui"],
    do: {:ok, "reload_scoped", %{"scope" => scope}}

  defp build_reload_request(other),
    do: {:error, "invalid `--scope` #{inspect(other)}; expected one of: all, server, ui"}

  defp run_control(action, argv, opts, write, write_err) do
    with {:ok, flags, []} <- parse_control_args(argv, allow_json: true),
         {:ok, result} <- ControlClient.call(action, %{}, merge_control_opts(opts, flags)) do
      format_control_output(action, result, Keyword.get(flags, :json, false), write)
      0
    else
      {:ok, _flags, extra} ->
        write_err.("error: unexpected arguments: #{Enum.join(extra, " ")}")
        1

      {:error, reason} ->
        write_err.("error: #{reason}")
        1
    end
  end

  defp run_safe_mode(argv, opts, write, write_err) do
    with {:ok, flags, [sub]} when sub in ["enter", "exit"] <-
           parse_control_args(argv, allow_json: true),
         action <- if(sub == "enter", do: "enter_safe_mode", else: "restart_full"),
         {:ok, result} <- ControlClient.call(action, %{}, merge_control_opts(opts, flags)) do
      format_control_output(action, result, Keyword.get(flags, :json, false), write)
      0
    else
      {:ok, _flags, _pos} ->
        write_err.(
          "error: usage: helyx safe-mode <enter|exit> [--product NAME | --data-dir DIR] [--json]"
        )

        1

      {:error, reason} ->
        write_err.("error: #{reason}")
        1
    end
  end

  defp run_guide(argv, opts, write, write_err) do
    with {:ok, flags, [topic]} <- parse_control_args(argv, allow_json: true),
         {:ok, result} <-
           ControlClient.call("guide", %{"topic" => topic}, merge_control_opts(opts, flags)) do
      if Keyword.get(flags, :json, false) do
        write.(JSON.encode!(result))
      else
        write.(Map.get(result, "content", ""))
      end

      0
    else
      {:ok, _flags, _pos} ->
        write_err.(
          "error: usage: helyx guide <topic|Helyx.Module> [--product NAME | --data-dir DIR]"
        )

        1

      {:error, reason} ->
        write_err.("error: #{reason}")
        1
    end
  end

  defp run_op(argv, opts, write, write_err) do
    with {:ok, flags, pos} <- parse_control_args(argv, allow_json: true),
         {:ok, op, op_params} <- parse_op_positional(pos),
         {:ok, result} <-
           ControlClient.call(
             "invoke",
             %{"op" => op, "params" => op_params},
             merge_control_opts(opts, flags)
           ) do
      write.(JSON.encode!(result))
      0
    else
      {:error, reason} ->
        write_err.("error: #{reason}")
        1
    end
  end

  defp parse_op_positional([op]) when is_binary(op) and op != "", do: {:ok, op, %{}}

  defp parse_op_positional([op, raw_json]) when is_binary(op) and op != "" do
    case decode_json_object(raw_json) do
      {:ok, map} -> {:ok, op, map}
      :error -> {:error, "params must be a valid JSON object"}
    end
  end

  defp parse_op_positional(_other) do
    {:error, "usage: helyx op <name> [json_params] [--product NAME | --data-dir DIR] [--json]"}
  end

  defp decode_json_object(raw) do
    case JSON.decode!(raw) do
      map when is_map(map) -> {:ok, map}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp run_mcp(argv, opts, write_err) do
    with {:ok, flags, []} <- parse_control_args(argv, allow_json: false),
         :ok <- validate_target_flags(flags) do
      MCP.serve(merge_control_opts(opts, flags))
    else
      {:ok, _flags, extra} ->
        write_err.("error: unexpected arguments: #{Enum.join(extra, " ")}")
        1

      {:error, reason} ->
        write_err.("error: #{reason}")
        1
    end
  end

  defp validate_target_flags(flags) do
    case {Keyword.fetch(flags, :product), Keyword.fetch(flags, :data_dir)} do
      {{:ok, _}, {:ok, _}} ->
        {:error, "pass either `--product` or `--data-dir`, not both"}

      {{:ok, p}, :error} when not is_binary(p) or p == "" ->
        {:error, "invalid `--product`: expected non-empty product name"}

      {:error, {:ok, d}} when not is_binary(d) or d == "" ->
        {:error, "invalid `--data-dir`: expected non-empty directory path"}

      _ ->
        :ok
    end
  end

  defp parse_control_args(argv, opts) do
    strict =
      [product: :string, data_dir: :string] ++
        if(Keyword.get(opts, :allow_json, false), do: [json: :boolean], else: []) ++
        if(Keyword.get(opts, :allow_scope, false), do: [scope: :string], else: [])

    case OptionParser.parse(argv, strict: strict) do
      {flags, pos, []} ->
        {:ok, flags, pos}

      {_flags, _pos, invalid} ->
        bad = Enum.map_join(invalid, ", ", fn {k, _} -> k end)
        {:error, "unknown or invalid option(s): #{bad}"}
    end
  end

  defp merge_control_opts(opts, flags) do
    opts
    |> maybe_put_flag(:product, Keyword.get(flags, :product))
    |> maybe_put_flag(:data_dir, Keyword.get(flags, :data_dir))
  end

  defp maybe_put_flag(opts, _key, nil), do: opts
  defp maybe_put_flag(opts, key, val), do: Keyword.put(opts, key, val)

  defp format_control_output(_action, result, true, write), do: write.(JSON.encode!(result))

  defp format_control_output("status", result, false, write) do
    lines = [
      "app: #{result["app"] || "unknown"}",
      "mode: #{result["mode"]} (running: #{result["running"]})",
      "can_reload: #{result["can_reload"]}",
      if(result["source_dir"], do: "source_dir: #{result["source_dir"]}"),
      "plugins: #{format_list(result["plugins"])}",
      "children: #{format_list(result["children"])}",
      if(result["last_error"], do: "last_error: #{result["last_error"]}")
    ]

    write.(lines |> Enum.reject(&is_nil/1) |> Enum.join("\n"))
  end

  defp format_control_output("reload", result, false, write) do
    ui_suffix =
      case result["ui"] do
        %{"status" => status, "sha" => sha} when is_binary(sha) and sha != "" ->
          ", ui: #{status} (#{String.slice(sha, 0, 8)})"

        %{"status" => status} when is_binary(status) and status != "none" ->
          ", ui: #{status}"

        _ ->
          ""
      end

    write.(
      "Reloaded (loaded: #{length(result["loaded"] || [])}, " <>
        "unloaded: #{length(result["unloaded"] || [])}, " <>
        "plugins: #{format_list(result["plugins"])}#{ui_suffix})"
    )
  end

  defp format_control_output("ops", %{"ops" => ops}, false, write) when is_list(ops) do
    case ops do
      [] ->
        write.("No product wire extensions registered.")

      list ->
        lines = Enum.map(list, fn op -> "#{op["name"]} (#{op["access"]})" end)
        write.(Enum.join(lines, "\n"))
    end
  end

  defp format_control_output(_action, %{"message" => msg}, false, write), do: write.(msg)
  defp format_control_output(_action, result, false, write), do: write.(JSON.encode!(result))

  defp format_list(list) when is_list(list) and list != [], do: Enum.join(list, ", ")
  defp format_list(_), do: "none"

  defp print_success(%{spec: spec, files: files}, detected, write) do
    rel_dir = Path.relative_to_cwd(spec.dir)
    steps = spec |> Scaffold.next_steps() |> Enum.map_join("\n", &("  " <> &1))

    write.("#{spec.display_name} is ready in #{rel_dir} (#{length(files)} files).")

    if detected do
      write.("Default model: #{detected.model} (#{detected.label})")
    end

    write.("""

    Next steps:
    #{steps}
    """)
  end

  defp interactive_tty? do
    case :io.columns() do
      {:ok, _} -> true
      _ -> false
    end
  end
end
