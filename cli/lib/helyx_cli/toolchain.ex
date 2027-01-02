defmodule HelyxCLI.Toolchain do
  @moduledoc false
  # Resolves the project's Elixir (`mix`) toolchain, honoring `.tool-versions`
  # via `mise` when present and checking the Elixir version against `mix.exs`.

  alias HelyxCLI.{Catalog, CodeBridge}

  @type resolved :: %{mix: Path.t(), env: [{String.t(), String.t()}]}

  @doc "Resolves `mix` and any required env overrides (such as `mise`'s PATH) for `project_dir`."
  @spec resolve_mix(Path.t() | nil, keyword()) :: {:ok, resolved()} | {:error, String.t()}
  def resolve_mix(project_dir \\ nil, opts \\ []) do
    mise = find_tool("mise", opts)

    case try_mise(project_dir, mise, opts) do
      {:ok, resolved} ->
        {:ok, resolved}

      {:fallback, mise_err} ->
        resolve_from_path(project_dir, mise, mise_err, opts)
    end
  end

  defp try_mise(project_dir, mise, opts) do
    if use_mise?(project_dir, mise) do
      env_opts = CodeBridge.clean_cmd_env_opts([], opts)

      # Omit `stderr_to_stdout` so mise warnings never corrupt JSON stdout.
      case run_cmd(mise, ["-q", "env", "--json"], [cd: project_dir] ++ env_opts, opts) do
        {out, 0} ->
          resolve_mise_env(out, project_dir, mise, opts)

        {_out, _status} ->
          {:fallback, :mise_failed}
      end
    else
      {:fallback, nil}
    end
  end

  defp resolve_mise_env(out, project_dir, mise, opts) do
    with {:ok, %{"PATH" => mise_path} = env_map} when is_binary(mise_path) and mise_path != "" <-
           decode_json_map(out),
         mix_exe when is_binary(mix_exe) <- find_in_path(mise_path, "mix"),
         extra_env = extract_string_env(env_map),
         :ok <- check_elixir_version(project_dir, mix_exe, extra_env, mise, opts) do
      {:ok, %{mix: mix_exe, env: extra_env}}
    else
      {:error, reason} -> {:fallback, reason}
      _ -> {:fallback, :mise_no_mix}
    end
  end

  defp resolve_from_path(project_dir, mise, mise_err, opts) do
    case find_tool("mix", opts) do
      mix_exe when is_binary(mix_exe) ->
        case check_elixir_version(project_dir, mix_exe, [], mise, opts) do
          :ok -> {:ok, %{mix: mix_exe, env: []}}
          {:error, reason} -> {:error, reason}
        end

      nil ->
        {:error, missing_mix_error(project_dir, mise, mise_err)}
    end
  end

  defp missing_mix_error(project_dir, mise, mise_err)
       when is_binary(project_dir) and is_binary(mise) and not is_nil(mise_err) do
    case mise_err do
      msg when is_binary(msg) -> msg
      _ -> mise_install_hint(project_dir)
    end
  end

  defp missing_mix_error(_project_dir, mise, _mise_err), do: missing_mix_hint(mise)

  defp use_mise?(project_dir, mise) do
    is_binary(project_dir) and is_binary(mise) and
      File.regular?(Path.join(project_dir, ".tool-versions"))
  end

  @doc false
  @spec verify_elixir_version(Path.t() | nil, Path.t(), [{String.t(), String.t()}], keyword()) ::
          :ok | {:error, String.t()}
  def verify_elixir_version(project_dir, mix_exe, extra_env, opts \\ []) do
    check_elixir_version(project_dir, mix_exe, extra_env, nil, opts)
  end

  defp check_elixir_version(nil, _mix_exe, _extra_env, _mise, _opts), do: :ok

  defp check_elixir_version(project_dir, mix_exe, extra_env, mise, opts) do
    case read_elixir_requirement(project_dir) do
      nil ->
        :ok

      req ->
        verify_mix_version(project_dir, mix_exe, extra_env, req, mise, opts)
    end
  end

  defp verify_mix_version(project_dir, mix_exe, extra_env, req, mise, opts) do
    env_opts = CodeBridge.clean_cmd_env_opts(extra_env, opts)

    case run_cmd(
           mix_exe,
           ["--version"],
           [cd: project_dir, stderr_to_stdout: true] ++ env_opts,
           opts
         ) do
      {out, 0} ->
        check_parsed_version(parse_elixir_version(out), project_dir, mix_exe, req, mise)

      {out, _status} ->
        {:error,
         "failed to run `#{mix_exe} --version`: #{String.trim(out)}\n#{upgrade_hint(project_dir, mise)}"}
    end
  end

  defp check_parsed_version({:ok, ver}, project_dir, mix_exe, req, mise) do
    if Version.match?(ver, req),
      do: :ok,
      else: {:error, version_mismatch_hint(ver, project_dir, mix_exe, req, mise)}
  end

  defp check_parsed_version(:error, project_dir, mix_exe, _req, mise) do
    {:error,
     "could not determine Elixir version from `#{mix_exe} --version`.\n#{upgrade_hint(project_dir, mise)}"}
  end

  @doc false
  @spec parse_elixir_version(String.t()) :: {:ok, String.t()} | :error
  def parse_elixir_version(output) when is_binary(output) do
    with [_, token] <- Regex.run(~r/^(?:Mix|Elixir)\s+(\S+)/m, output),
         {:ok, %Version{}} <- Version.parse(token) do
      {:ok, token}
    else
      _ -> :error
    end
  end

  @doc false
  @spec read_elixir_requirement(Path.t()) :: String.t() | nil
  def read_elixir_requirement(project_dir) do
    mix_exs = Path.join(project_dir, "mix.exs")

    with {:ok, raw} <- File.read(mix_exs),
         {:ok, ast} <- Code.string_to_quoted(raw),
         req when is_binary(req) <- extract_elixir_req(ast),
         {:ok, _parsed} <- Version.parse_requirement(req) do
      req
    else
      _ -> nil
    end
  end

  defp extract_elixir_req(ast) do
    {_ast, found} =
      Macro.prewalk(ast, nil, fn
        {:elixir, req} = node, nil when is_binary(req) -> {node, req}
        node, acc -> {node, acc}
      end)

    found
  end

  defp run_cmd(exe, args, cmd_opts, opts) do
    case Keyword.get(opts, :run_cmd) do
      fun when is_function(fun, 3) -> fun.(exe, args, cmd_opts)
      _ -> System.cmd(exe, args, cmd_opts)
    end
  end

  defp find_tool(name, opts) do
    case Keyword.get(opts, :find_executable) do
      fun when is_function(fun, 1) ->
        fun.(name)

      _ ->
        from_path =
          case CodeBridge.clean_path(opts) do
            path when is_binary(path) -> find_in_path(path, name)
            _ -> System.find_executable(name)
          end

        from_path || fallback_mise_path(name, opts)
    end
  end

  defp fallback_mise_path("mise", opts) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)
    home = get_env.("HOME")

    candidates =
      Enum.reject(
        [
          if(is_binary(home) and home != "", do: Path.join(home, ".local/bin/mise")),
          "/opt/homebrew/bin/mise"
        ],
        &is_nil/1
      )

    Enum.find(candidates, &executable_file?/1)
  end

  defp fallback_mise_path(_name, _opts), do: nil

  defp find_in_path(path, name) do
    path
    |> String.split(":", trim: true)
    |> Enum.find_value(fn dir ->
      candidate = Path.join(dir, name)
      if executable_file?(candidate), do: candidate
    end)
  end

  defp executable_file?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  defp extract_string_env(map) do
    for {k, v} <- map, is_binary(k) and is_binary(v), do: {k, v}
  end

  defp decode_json_map(raw) do
    case JSON.decode!(raw) do
      map when is_map(map) -> {:ok, map}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp missing_mix_hint(mise) do
    if is_binary(mise) do
      """
      Elixir (`mix`) is not installed for this project yet.
      `mise` is available — run:
        mise install
      Then re-run `helyx dev`.
      """
    else
      """
      Elixir (`mix`) is required to run a Helyx product locally.
      Install Elixir #{Catalog.elixir_version()} / OTP #{Catalog.erlang_version()} via mise (https://mise.jdx.dev) or Homebrew:
        brew install elixir
      Then re-run `helyx dev`.
      """
    end
    |> String.trim_trailing()
  end

  defp mise_install_hint(project_dir) do
    """
    `mise` could not activate the Elixir/OTP toolchain pinned in #{Path.join(project_dir, ".tool-versions")}.
    Run:
      mise install
    Then re-run `helyx dev`.
    """
    |> String.trim_trailing()
  end

  defp version_mismatch_hint(actual, project_dir, mix_exe, req, mise) do
    "found Elixir #{actual} at #{mix_exe}, but mix.exs requires #{req}.\n#{upgrade_hint(project_dir, mise)}"
  end

  defp upgrade_hint(project_dir, mise) do
    if use_mise?(project_dir, mise) do
      "Run `mise install` to install the version pinned in .tool-versions, then re-run `helyx dev`."
    else
      "Install Elixir #{Catalog.elixir_version()} / OTP #{Catalog.erlang_version()} (via mise or `brew upgrade elixir`), then re-run `helyx dev`."
    end
  end
end
