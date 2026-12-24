defmodule Mix.Tasks.Helyx.Audit do
  @moduledoc """
  Audits locked Hex dependencies across every shipped Mix project (root,
  `plugins/*`, and `apps/*`) for retired packages and security advisories.

  Requires Hex `>= 2.8.0` (`mix local.hex`), fetched locked dependencies in each
  project (`mix deps.get --check-locked`), and network access to the Hex
  registry (`HEX_OFFLINE=0` is set explicitly so saved Hex offline config cannot
  mask new advisories). Manifests and lockfiles are never modified.

  Usage (from the repository root):

      for d in . plugins/* apps/*; do (cd "$d" && mix deps.get --check-locked); done
      mix helyx.audit
      mix helyx.audit plugins/bundled apps/coding_agent
      mix helyx.audit --exceptions .helyx/hex-audit-exceptions.json

  ## Approved exceptions

  When `.helyx/hex-audit-exceptions.json` exists (or a file is passed via
  `--exceptions`), it must contain a JSON array of narrow, time-limited
  exception objects:

      [
        {
          "project": "plugins/bundled",
          "advisory": "CVE-2026-155471",
          "reason": "Tracking upgrade; Plug.Upload is not exposed.",
          "expires": "2027-02-01"
        }
      ]

  Each entry targets one discovered `project`, specifies either `advisory`
  (a single advisory ID) or `retirement` (pinned as `package@version`), gives a
  non-empty `reason`, and carries an ISO-8601 `expires` date (`YYYY-MM-DD`) at
  most 90 days ahead. Unapproved ignores in `mix.exs` or global Hex config are
  overridden, and expired, malformed, or unused exceptions fail the audit
  (`--check-unused-ignores` is always enabled).
  """

  use Mix.Task

  @shortdoc "Audit locked Hex dependencies across all shipped Mix projects"
  @min_hex_version "2.8.0"
  @max_exception_days 90
  @default_exceptions ".helyx/hex-audit-exceptions.json"
  @allowed_keys MapSet.new(["project", "advisory", "retirement", "reason", "expires"])
  @findings_markers [
    "Found packages with security advisories",
    "Found retired packages",
    "Found unused ignore entries",
    "Denied:"
  ]
  @error_markers [
    "** (Mix)",
    "Could not audit these locked packages",
    "Failed to fetch",
    "the registry entry could not be fetched",
    "Unchecked dependencies"
  ]

  @type status :: :clean | :findings | :error
  @type project_result :: %{path: String.t(), status: status(), output: String.t()}

  @doc "Minimum Hex version required for security advisory auditing."
  @spec min_hex_version() :: String.t()
  def min_hex_version, do: @min_hex_version

  @impl true
  def run(args) do
    {opts, paths} = parse_args!(args)

    case audit(Keyword.put(opts, :paths, paths)) do
      {:ok, _results} ->
        :ok

      {:error, reason} ->
        Mix.raise(format_failure(reason))
    end
  end

  @doc """
  Discovers Mix projects under `root` via the root Mix project's `projects/1`
  discovery function.
  """
  @spec projects(String.t()) :: {:ok, [String.t()]} | {:error, :not_helyx_root}
  def projects(root \\ File.cwd!()) do
    project = Mix.Project.get()

    if project && function_exported?(project, :projects, 1) do
      {:ok, project.projects(root)}
    else
      {:error, :not_helyx_root}
    end
  end

  @doc """
  Runs `mix hex.audit --check-unused-ignores` across all target projects under
  `root` and returns `{:ok, results}` when every project is clean, or
  `{:error, reason}` when Hex is too old, exceptions are invalid/expired, or
  any project reports findings or an audit/network error.

  Every target project is checked and reported even when an earlier one fails.
  """
  @spec audit(keyword()) :: {:ok, [project_result()]} | {:error, term()}
  def audit(opts \\ []) do
    root = Keyword.get(opts, :root, File.cwd!())
    runner = Keyword.get(opts, :runner, &default_runner/3)
    printer = Keyword.get(opts, :printer, fn line -> Mix.shell().info(line) end)
    today = Keyword.get(opts, :today, Date.utc_today())

    with {:ok, discovered} <- projects(root),
         {:ok, target_paths} <- select_paths(Keyword.get(opts, :paths, []), discovered),
         :ok <- check_hex_version(root, runner),
         {:ok, exceptions} <- load_exceptions(root, opts[:exceptions], discovered, today) do
      results = Enum.map(target_paths, &audit_project(root, &1, exceptions, runner, printer))
      print_summary(results, printer)

      if Enum.all?(results, &(&1.status == :clean)),
        do: {:ok, results},
        else: {:error, {:audit_failed, results}}
    end
  end

  defp parse_args!(args) do
    case OptionParser.parse(args, strict: [exceptions: :string]) do
      {opts, paths, []} ->
        {opts, paths}

      {_, _, invalid} ->
        bad = Enum.map_join(invalid, ", ", &elem(&1, 0))

        Mix.raise(
          "unknown option(s): #{bad}\nUsage: mix helyx.audit [--exceptions PATH] [PROJECT ...]"
        )
    end
  end

  defp select_paths([], []), do: {:error, :no_projects}
  defp select_paths([], discovered), do: {:ok, discovered}

  defp select_paths(requested, discovered) do
    known = MapSet.new(discovered)

    cleaned =
      requested
      |> Enum.map(fn path ->
        trimmed = String.trim_trailing(path, "/")
        if trimmed == "", do: ".", else: trimmed
      end)
      |> Enum.uniq()

    case Enum.reject(cleaned, &MapSet.member?(known, &1)) do
      [] -> {:ok, cleaned}
      unknown -> {:error, {:unknown_projects, unknown, discovered}}
    end
  end

  defp check_hex_version(root, runner) do
    case safe_run(runner, root, ["hex.info"], [{"MIX_EXS", nil}]) do
      {output, 0} -> parse_hex_version(output)
      {output, status} -> {:error, {:hex_unavailable, status, String.trim(output)}}
    end
  end

  defp parse_hex_version(output) do
    with [_, version] <- Regex.run(~r/^Hex:\s+(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)/m, output),
         {:ok, parsed} <- Version.parse(version) do
      if Version.compare(parsed, @min_hex_version) != :lt,
        do: :ok,
        else: {:error, {:hex_too_old, version, @min_hex_version}}
    else
      _ -> {:error, {:hex_version_unknown, String.trim(output)}}
    end
  end

  defp load_exceptions(root, explicit_path, discovered, today) do
    path = explicit_path || Path.join(root, @default_exceptions)

    cond do
      explicit_path != nil and not File.regular?(path) ->
        {:error, {:exceptions_file_missing, path}}

      not File.regular?(path) ->
        {:ok, %{}}

      true ->
        parse_exceptions_file(path, MapSet.new(discovered), today)
    end
  end

  defp parse_exceptions_file(path, known_projects, today) do
    with {:ok, raw} <- File.read(path),
         {:ok, entries} when is_list(entries) <- decode_unique_json(raw) do
      validate_exceptions(entries, known_projects, today)
    else
      {:error, reason} -> {:error, {:invalid_exceptions, path, reason}}
      {:ok, _other} -> {:error, {:invalid_exceptions, path, :expected_array}}
    end
  end

  # Self-contained unique-key JSON decode so the task runs from mix.exs even on a fresh checkout.
  defp decode_unique_json(text) do
    with {:ok, value} <- JSON.decode(text) do
      JSON.decode(text, :ok, object_finish: &unique_object/2)
      {:ok, value}
    end
  catch
    :throw, :duplicate_key -> {:error, :duplicate_key}
  end

  defp unique_object(pairs, acc) do
    map = Map.new(pairs)
    if map_size(map) == length(pairs), do: {map, acc}, else: throw(:duplicate_key)
  end

  defp validate_exceptions(entries, known_projects, today) do
    entries
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, %{}}, fn {entry, idx}, {:ok, acc} ->
      case validate_exception(entry, idx, known_projects, today) do
        {:ok, {project, kind, value}} -> {:cont, {:ok, put_exception(acc, project, kind, value)}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp put_exception(acc, project, kind, value) do
    Map.update(acc, project, %{kind => [value]}, fn bucket ->
      Map.update(bucket, kind, [value], &(&1 ++ [value]))
    end)
  end

  defp validate_exception(%{} = entry, idx, known_projects, today) do
    with :ok <- valid_keys(entry, idx),
         {:ok, project} <- valid_project(entry["project"], known_projects, idx),
         {:ok, {kind, value}} <- valid_target(entry["advisory"], entry["retirement"], idx),
         :ok <- valid_reason(entry["reason"], idx),
         :ok <- valid_expiry(entry["expires"], today, idx, project, value) do
      {:ok, {project, kind, value}}
    end
  end

  defp validate_exception(_other, idx, _known, _today),
    do: {:error, {:invalid_exception, idx, "must be a JSON object"}}

  defp valid_keys(entry, idx) do
    unknown =
      entry |> Map.keys() |> Enum.reject(&MapSet.member?(@allowed_keys, &1)) |> Enum.sort()

    if unknown == [],
      do: :ok,
      else: {:error, {:invalid_exception, idx, "unknown field(s): #{Enum.join(unknown, ", ")}"}}
  end

  defp valid_project(project, known, idx) when is_binary(project) do
    if MapSet.member?(known, project),
      do: {:ok, project},
      else: {:error, {:invalid_exception, idx, "unknown project #{inspect(project)}"}}
  end

  defp valid_project(_project, _known, idx),
    do: {:error, {:invalid_exception, idx, "project must be a string"}}

  defp valid_target(advisory, nil, idx) when is_binary(advisory) do
    if Regex.match?(~r/\A[A-Za-z0-9._-]+\z/, advisory),
      do: {:ok, {:advisories, advisory}},
      else: {:error, {:invalid_exception, idx, "advisory must be a single non-empty ID"}}
  end

  defp valid_target(nil, retirement, idx) when is_binary(retirement) do
    with [_, version] <- Regex.run(~r/\A[a-z][a-z0-9_]*@(.+)\z/, retirement),
         {:ok, _parsed} <- Version.parse(version) do
      {:ok, {:retirements, retirement}}
    else
      _ ->
        {:error,
         {:invalid_exception, idx, "retirement must be pinned as package@version (valid SemVer)"}}
    end
  end

  defp valid_target(_advisory, _retirement, idx),
    do: {:error, {:invalid_exception, idx, "must set exactly one of advisory or retirement"}}

  defp valid_reason(reason, idx) when is_binary(reason) do
    if String.trim(reason) != "",
      do: :ok,
      else: {:error, {:invalid_exception, idx, "reason must be a non-empty string"}}
  end

  defp valid_reason(_reason, idx),
    do: {:error, {:invalid_exception, idx, "reason must be a non-empty string"}}

  defp valid_expiry(expires, today, idx, project, target) when is_binary(expires) do
    case Date.from_iso8601(expires) do
      {:ok, date} -> check_expiry_window(date, today, idx, project, target, expires)
      {:error, _} -> {:error, {:invalid_exception, idx, "expires must be an ISO-8601 date"}}
    end
  end

  defp valid_expiry(_expires, _today, idx, _project, _target),
    do: {:error, {:invalid_exception, idx, "expires must be an ISO-8601 date"}}

  defp check_expiry_window(date, today, idx, project, target, expires) do
    days = Date.diff(date, today)

    cond do
      days < 0 ->
        {:error, {:expired_exception, idx, project, target, expires}}

      days > @max_exception_days ->
        {:error,
         {:invalid_exception, idx, "expires must be within #{@max_exception_days} days of today"}}

      true ->
        :ok
    end
  end

  defp audit_project(root, rel_path, exceptions, runner, printer) do
    dir = Path.join(root, rel_path)
    lock_path = Path.join(dir, "mix.lock")
    bucket = Map.get(exceptions, rel_path, %{})

    result =
      if File.regular?(lock_path) do
        env = project_env(bucket)
        {output, exit_code} = safe_run(runner, dir, ["hex.audit", "--check-unused-ignores"], env)

        %{
          path: rel_path,
          status: classify(exit_code, output, bucket),
          output: String.trim(output)
        }
      else
        %{path: rel_path, status: :error, output: "missing mix.lock"}
      end

    print_project(result, printer)
    result
  end

  # Use HEX_OFFLINE=0 to override saved Hex offline config, and "," to override any
  # unapproved mix.exs or global Hex ignore lists (Hex skips empty string env vars).
  defp project_env(bucket) do
    [
      {"MIX_EXS", nil},
      {"HEX_OFFLINE", "0"},
      {"HEX_IGNORE_ADVISORIES", csv_or_override(Map.get(bucket, :advisories, []))},
      {"HEX_IGNORE_RETIREMENTS", csv_or_override(Map.get(bucket, :retirements, []))}
    ]
  end

  defp csv_or_override([]), do: ","
  defp csv_or_override(items), do: Enum.join(items, ",")

  @doc false
  @spec classify(non_neg_integer(), String.t(), map()) :: status()
  def classify(exit_code, output, bucket \\ %{})

  def classify(0, output, bucket) do
    cond do
      Enum.any?(@error_markers, &String.contains?(output, &1)) ->
        :error

      String.contains?(output, "No retired or security advisory packages found") ->
        :clean

      approved_ignored_output?(output, bucket) ->
        :clean

      true ->
        :error
    end
  end

  def classify(_exit_code, output, _bucket) do
    cond do
      Enum.any?(@error_markers, &String.contains?(output, &1)) -> :error
      Enum.any?(@findings_markers, &String.contains?(output, &1)) -> :findings
      true -> :error
    end
  end

  defp approved_ignored_output?(output, bucket) do
    has_adv = String.contains?(output, "Ignored advisories:")
    has_ret = String.contains?(output, "Ignored retired")
    adv_ok = not has_adv or Map.get(bucket, :advisories, []) != []
    ret_ok = not has_ret or Map.get(bucket, :retirements, []) != []
    (has_adv or has_ret) and adv_ok and ret_ok
  end

  defp print_project(%{path: path, status: status, output: output}, printer) do
    printer.("==> helyx.audit #{path}: #{status}")
    if output != "", do: printer.(output)
  end

  defp print_summary(results, printer) do
    lines =
      Enum.map(results, fn %{path: path, status: status} ->
        "  #{path}: #{status}"
      end)

    printer.(Enum.join(["==> helyx.audit summary:" | lines], "\n"))
  end

  defp format_failure(:not_helyx_root),
    do: "mix helyx.audit must be run from the Helyx repository root"

  defp format_failure(:no_projects), do: "no Mix projects found to audit"

  defp format_failure({:unknown_projects, unknown, valid}) do
    "unknown project(s): #{Enum.join(unknown, ", ")} (valid: #{Enum.join(valid, ", ")})"
  end

  defp format_failure({:hex_unavailable, status, output}) do
    "could not check Hex version (`mix hex.info` exited #{status}): #{output}"
  end

  defp format_failure({:hex_too_old, found, required}) do
    "Hex >= #{required} is required for security advisory auditing (found #{found}); run `mix local.hex`"
  end

  defp format_failure({:hex_version_unknown, output}) do
    "could not parse Hex version from `mix hex.info`: #{output}"
  end

  defp format_failure({:exceptions_file_missing, path}),
    do: "exceptions file not found: #{path}"

  defp format_failure({:invalid_exceptions, path, reason}),
    do: "invalid exceptions file #{path}: #{inspect(reason)}"

  defp format_failure({:invalid_exception, idx, msg}),
    do: "invalid audit exception ##{idx}: #{msg}"

  defp format_failure({:expired_exception, idx, project, target, expires}) do
    "expired audit exception ##{idx} (#{project}, #{target}) expired on #{expires}"
  end

  defp format_failure({:audit_failed, results}) do
    findings = for %{path: p, status: :findings} <- results, do: p
    errors = for %{path: p, status: :error} <- results, do: p

    parts =
      []
      |> maybe_append("unresolved findings in: " <> Enum.join(findings, ", "), findings != [])
      |> maybe_append("incomplete/registry error in: " <> Enum.join(errors, ", "), errors != [])

    "hex.audit failed — " <> Enum.join(parts, "; ")
  end

  defp maybe_append(list, _item, false), do: list
  defp maybe_append(list, item, true), do: list ++ [item]

  defp safe_run(runner, dir, argv, env) do
    runner.(dir, argv, env)
  rescue
    error in [ErlangError, File.Error] ->
      {"failed to run mix #{Enum.join(argv, " ")}: #{Exception.message(error)}", 1}
  end

  defp default_runner(dir, argv, env) do
    System.cmd("mix", argv, cd: dir, env: env, stderr_to_stdout: true)
  end
end
