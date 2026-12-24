defmodule Mix.Tasks.Helyx.AuditTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Helyx.Audit

  @moduletag :tmp_dir

  @hex_info_ok "Hex:    2.8.0\nElixir: 1.20.5\nOTP:    28.5.0.6\n"
  @clean_out "No retired or security advisory packages found\n"
  @advisory_out """
  Advisories:
    plug 1.20.6 - EEF-CVE-2026-155471 (LOW)

  Found packages with security advisories
  """
  @ignored_advisory_out """
  Ignored advisories:
    plug 1.20.6 - EEF-CVE-2026-155471 (LOW)
  """
  @registry_err """
  Failed to fetch record for plug from registry
  {:failed_connect, [{:to_address, {~c"127.0.0.1", 1}}, {:inet, [:inet], :econnrefused}]}
  ** (Mix) Could not audit these locked packages:

    plug 1.20.6: the registry entry could not be fetched
  """

  defp seed_workspace(dir, opts \\ []) do
    projects =
      Keyword.get(opts, :projects, [".", "plugins/bundled", "plugins/tui", "apps/coding_agent"])

    omit_lock = MapSet.new(Keyword.get(opts, :omit_lock, []))

    for rel <- projects do
      path = Path.join(dir, rel)
      File.mkdir_p!(path)
      File.write!(Path.join(path, "mix.exs"), "# manifest #{rel}\n")
      unless MapSet.member?(omit_lock, rel), do: File.write!(Path.join(path, "mix.lock"), "%{}\n")
    end

    projects
  end

  defp snapshot_files(dir, projects) do
    for rel <- projects, file <- ["mix.exs", "mix.lock"], into: %{} do
      full = Path.join([dir, rel, file])
      {Path.join(rel, file), File.read(full)}
    end
  end

  defp collect_printer do
    {:ok, agent} = Agent.start_link(fn -> [] end)
    printer = fn line -> Agent.update(agent, &(&1 ++ [line])) end
    {printer, fn -> Agent.get(agent, &Enum.join(&1, "\n")) end}
  end

  test "clean run audits every discovered project, prints every path, and leaves files unchanged",
       %{tmp_dir: dir} do
    projects = seed_workspace(dir)
    before = snapshot_files(dir, projects)
    {printer, output} = collect_printer()
    parent = self()

    runner = fn cwd, argv, env ->
      send(parent, {:cmd, Path.relative_to(cwd, dir), argv, env})

      case argv do
        ["hex.info"] -> {@hex_info_ok, 0}
        ["hex.audit", "--check-unused-ignores"] -> {@clean_out, 0}
      end
    end

    assert {:ok, results} = Audit.audit(root: dir, runner: runner, printer: printer)
    assert Enum.map(results, &{&1.path, &1.status}) == Enum.map(projects, &{&1, :clean})
    assert snapshot_files(dir, projects) == before

    for rel <- projects do
      assert_received {:cmd, ^rel, ["hex.audit", "--check-unused-ignores"], env}
      assert {"MIX_EXS", nil} in env
      assert {"HEX_OFFLINE", "0"} in env
      assert {"HEX_IGNORE_ADVISORIES", ","} in env
      assert {"HEX_IGNORE_RETIREMENTS", ","} in env
    end

    text = output.()
    for rel <- projects, do: assert(text =~ "  #{rel}: clean")
  end

  test "a finding in one nested project still audits and prints all remaining projects and fails",
       %{tmp_dir: dir} do
    seed_workspace(dir)
    {printer, output} = collect_printer()

    runner = fn cwd, argv, _env ->
      case {Path.relative_to(cwd, dir), argv} do
        {_, ["hex.info"]} -> {@hex_info_ok, 0}
        {"plugins/bundled", ["hex.audit", "--check-unused-ignores"]} -> {@advisory_out, 1}
        {_, ["hex.audit", "--check-unused-ignores"]} -> {@clean_out, 0}
      end
    end

    assert {:error, {:audit_failed, results}} =
             Audit.audit(root: dir, runner: runner, printer: printer)

    assert Enum.map(results, &{&1.path, &1.status}) == [
             {".", :clean},
             {"plugins/bundled", :findings},
             {"plugins/tui", :clean},
             {"apps/coding_agent", :clean}
           ]

    text = output.()
    assert text =~ "==> helyx.audit plugins/bundled: findings"
    assert text =~ "EEF-CVE-2026-155471"
    for rel <- [".", "plugins/tui", "apps/coding_agent"], do: assert(text =~ "  #{rel}: clean")
    assert text =~ "  plugins/bundled: findings"
  end

  test "unavailable service, launch failure, missing lockfile, unapproved ignore, and old Hex fail",
       %{tmp_dir: dir} do
    seed_workspace(dir, omit_lock: ["plugins/tui"])
    {printer, output} = collect_printer()

    runner = fn cwd, argv, _env ->
      case {Path.relative_to(cwd, dir), argv} do
        {_, ["hex.info"]} ->
          {@hex_info_ok, 0}

        {".", ["hex.audit", "--check-unused-ignores"]} ->
          raise ErlangError, original: :enoent

        {"plugins/bundled", ["hex.audit", "--check-unused-ignores"]} ->
          {@registry_err, 1}

        {"apps/coding_agent", ["hex.audit", "--check-unused-ignores"]} ->
          {@ignored_advisory_out, 0}
      end
    end

    assert {:error, {:audit_failed, results}} =
             Audit.audit(root: dir, runner: runner, printer: printer)

    assert Enum.map(results, &{&1.path, &1.status}) == [
             {".", :error},
             {"plugins/bundled", :error},
             {"plugins/tui", :error},
             {"apps/coding_agent", :error}
           ]

    text = output.()
    assert text =~ "  .: error"
    assert text =~ "  plugins/bundled: error"
    assert text =~ "  plugins/tui: error"
    assert text =~ "missing mix.lock"
    assert text =~ "  apps/coding_agent: error"

    # Outdated Hex fails before auditing because Hex < 2.8.0 lacks advisory checks.
    old_hex = fn _cwd, ["hex.info"], _env -> {"Hex:    2.7.0\n", 0} end

    assert {:error, {:hex_too_old, "2.7.0", "2.8.0"}} =
             Audit.audit(root: dir, runner: old_hex, printer: fn _ -> :ok end)
  end

  test "narrow time-limited exceptions accept Hex ignored output per project and reject invalid ones",
       %{tmp_dir: dir} do
    seed_workspace(dir)
    exc_dir = Path.join(dir, ".helyx")
    File.mkdir_p!(exc_dir)
    exc_path = Path.join(exc_dir, "hex-audit-exceptions.json")

    File.write!(
      exc_path,
      JSON.encode!([
        %{
          "project" => "plugins/bundled",
          "advisory" => "CVE-2026-155471",
          "reason" => "Tracked upgrade; Plug.Upload unused.",
          "expires" => "2026-06-30"
        }
      ])
    )

    parent = self()

    runner = fn cwd, argv, env ->
      rel = Path.relative_to(cwd, dir)
      send(parent, {:env, rel, Map.new(env)})

      case {rel, argv} do
        {_, ["hex.info"]} -> {@hex_info_ok, 0}
        {"plugins/bundled", ["hex.audit", "--check-unused-ignores"]} -> {@ignored_advisory_out, 0}
        {_, ["hex.audit", "--check-unused-ignores"]} -> {@clean_out, 0}
      end
    end

    assert {:ok, results} =
             Audit.audit(
               root: dir,
               runner: runner,
               printer: fn _ -> :ok end,
               today: ~D[2026-06-30]
             )

    assert Enum.all?(results, &(&1.status == :clean))

    assert_received {:env, "plugins/bundled",
                     %{
                       "HEX_IGNORE_ADVISORIES" => "CVE-2026-155471",
                       "HEX_IGNORE_RETIREMENTS" => ","
                     }}

    assert_received {:env, ".",
                     %{"HEX_IGNORE_ADVISORIES" => ",", "HEX_IGNORE_RETIREMENTS" => ","}}

    assert_received {:env, "apps/coding_agent",
                     %{"HEX_IGNORE_ADVISORIES" => ",", "HEX_IGNORE_RETIREMENTS" => ","}}

    # One day past expiry fails without trusting the exception.
    assert {:error, {:expired_exception, 1, "plugins/bundled", "CVE-2026-155471", "2026-06-30"}} =
             Audit.audit(
               root: dir,
               runner: runner,
               printer: fn _ -> :ok end,
               today: ~D[2026-07-01]
             )

    # Reject unknown project, blank reason, unknown field, unpinned/bad retirement, far expiry, duplicate keys.
    no_audit_runner = fn _cwd, argv, _env ->
      case argv do
        ["hex.info"] -> {@hex_info_ok, 0}
        other -> flunk("unexpected audit invocation for malformed exception: #{inspect(other)}")
      end
    end

    bad_entries = [
      %{
        "project" => "apps/nope",
        "advisory" => "CVE-1",
        "reason" => "ok",
        "expires" => "2026-06-30"
      },
      %{
        "project" => "plugins/bundled",
        "advisory" => "CVE-1",
        "reason" => "  ",
        "expires" => "2026-06-30"
      },
      %{
        "project" => "plugins/bundled",
        "advisory" => "CVE-1",
        "reason" => "ok",
        "expires" => "2026-06-30",
        "extra" => true
      },
      %{
        "project" => "plugins/bundled",
        "retirement" => "bunt@bad",
        "reason" => "ok",
        "expires" => "2026-06-30"
      },
      %{
        "project" => "plugins/bundled",
        "retirement" => "bunt",
        "reason" => "ok",
        "expires" => "2026-06-30"
      },
      %{
        "project" => "plugins/bundled",
        "advisory" => "CVE-1",
        "reason" => "ok",
        "expires" => "2099-12-31"
      }
    ]

    for entry <- bad_entries do
      File.write!(exc_path, JSON.encode!([entry]))

      assert {:error, {:invalid_exception, 1, _}} =
               Audit.audit(
                 root: dir,
                 runner: no_audit_runner,
                 printer: fn _ -> :ok end,
                 today: ~D[2026-06-01]
               ),
             inspect(entry)
    end

    File.write!(
      exc_path,
      ~s([{"project":"plugins/bundled","advisory":"CVE-1","advisory":"CVE-2","reason":"ok","expires":"2026-06-30"}])
    )

    assert {:error, {:invalid_exceptions, ^exc_path, :duplicate_key}} =
             Audit.audit(
               root: dir,
               runner: no_audit_runner,
               printer: fn _ -> :ok end,
               today: ~D[2026-06-01]
             )

    assert_raise Mix.Error, ~r/unknown option/, fn ->
      Audit.run(["--bogus"])
    end
  end
end
