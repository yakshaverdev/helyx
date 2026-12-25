defmodule Helyx.ProjectConfigTest do
  # `Helyx.ProjectConfig` (`docs/features/worktree-sessions.md`).
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Helyx.ProjectConfig
  alias Helyx.ProjectConfig.Script

  test "load/1 handles missing config, script order, flags, and max_scripts", %{tmp_dir: dir} do
    assert ProjectConfig.load(dir) == {:ok, %ProjectConfig{scripts: []}}

    write_scripts(dir, [
      script("deps", "mix deps.get", %{"name" => "Deps", "runOnWorktreeCreate" => true}),
      script("dev", "mix phx.server", %{"name" => "Dev", "icon" => "play"})
    ])

    assert {:ok, %ProjectConfig{scripts: [deps, dev]}} = ProjectConfig.load(dir)
    assert %Script{id: "deps", name: "Deps", command: "mix deps.get"} = deps
    assert deps.run_on_worktree_create
    assert %Script{id: "dev", name: "Dev", run_on_worktree_create: false} = dev

    write_scripts(dir, List.duplicate(script("a", "true"), ProjectConfig.max_scripts()))
    assert {:ok, _config} = ProjectConfig.load(dir)
  end

  test "load/1 rejects invalid JSON, bounds violations, and malformed scripts", %{tmp_dir: dir} do
    max_b = ProjectConfig.max_bytes()
    max_s = ProjectConfig.max_scripts()
    base = script("a", "true")
    enc = fn items -> JSON.encode!(%{"scripts" => items}) end
    over_b = ~s({"pad": "#{String.duplicate("a", max_b)}"})
    over_s = enc.(List.duplicate(base, max_s + 1))

    cases = [
      {"invalid JSON", "{", "project.json"},
      {"invalid UTF-8", <<"{\"scripts\": [\"", 0xFF, "\"]}">>, "project.json"},
      {"non-object", "[]", "project.json"},
      {"over max_bytes", over_b, "over #{max_b} bytes"},
      {"over max_scripts", over_s, "over #{max_s} scripts"},
      {"missing command", enc.([%{"id" => "a", "name" => "a"}]), "script 0"},
      {"non-string id", enc.([%{base | "id" => 1}]), "script 0"},
      {"non-boolean flag", enc.([Map.put(base, "runOnWorktreeCreate", "yes")]), "script 0"}
    ]

    for {label, raw, substr} <- cases do
      write_raw(dir, raw)
      res = ProjectConfig.load(dir)
      assert match?({:error, _}, res), "#{label}: expected error, got #{inspect(res)}"
      {:error, reason} = res
      assert reason =~ substr, "#{label}: expected #{inspect(substr)} in #{inspect(reason)}"
    end
  end

  defp script(id, command, extra \\ %{}),
    do: Map.merge(%{"id" => id, "name" => id, "command" => command}, extra)

  defp write_scripts(dir, scripts), do: write_raw(dir, JSON.encode!(%{"scripts" => scripts}))

  defp write_raw(dir, text) do
    File.mkdir_p!(Path.join(dir, ".helyx"))
    File.write!(Path.join(dir, ".helyx/project.json"), text)
  end
end
