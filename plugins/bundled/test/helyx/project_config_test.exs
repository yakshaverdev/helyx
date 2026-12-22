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
      script("dev", "mix phx.server", %{
        "name" => "Dev",
        "stopOnSettle" => true,
        "previewUrl" => "http://localhost:4000",
        "icon" => "play"
      })
    ])

    assert {:ok, %ProjectConfig{scripts: [deps, dev]}} = ProjectConfig.load(dir)
    assert %Script{id: "deps", name: "Deps", command: "mix deps.get"} = deps
    assert deps.run_on_worktree_create and not deps.run_on_settle and not deps.stop_on_settle
    assert %Script{id: "dev", name: "Dev", stop_on_settle: true, run_on_settle: false} = dev
    assert dev.preview_url == "http://localhost:4000"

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
      {"non-boolean flag", enc.([Map.put(base, "runOnSettle", "yes")]), "script 0"},
      {"non-string previewUrl", enc.([Map.put(base, "previewUrl", 1)]), "script 0"}
    ]

    for {label, raw, substr} <- cases do
      write_raw(dir, raw)
      res = ProjectConfig.load(dir)
      assert match?({:error, _}, res), "#{label}: expected error, got #{inspect(res)}"
      {:error, reason} = res
      assert reason =~ substr, "#{label}: expected #{inspect(substr)} in #{inspect(reason)}"
    end
  end

  test "run_settle_hooks/2 handles empty, order, failures, and deadline", %{tmp_dir: dir} do
    assert ProjectConfig.run_settle_hooks(dir) == {:ok, nil}
    settle = %{"runOnSettle" => true}

    write_scripts(dir, [
      script("one", "echo one >> log", settle),
      script("skip", "echo skip >> log"),
      script("two", "echo two >> log; echo done", settle)
    ])

    assert {:ok, out} = ProjectConfig.run_settle_hooks(dir)
    assert out =~ "done" and File.read!(Path.join(dir, "log")) == "one\ntwo\n"

    write_scripts(dir, [
      script("bad", "echo boom; exit 4", settle),
      script("after", "touch after", settle)
    ])

    assert {:error, reason} = ProjectConfig.run_settle_hooks(dir)
    for substr <- ["bad", "exit status 4", "boom"], do: assert(reason =~ substr, substr)
    refute File.exists?(Path.join(dir, "after"))

    write_scripts(dir, [script("slow", "sleep 30", settle)])
    assert {:error, timeout} = ProjectConfig.run_settle_hooks(dir, settle_ms: 2_000)
    assert timeout =~ "the group was released"
  end

  defp script(id, command, extra \\ %{}),
    do: Map.merge(%{"id" => id, "name" => id, "command" => command}, extra)

  defp write_scripts(dir, scripts), do: write_raw(dir, JSON.encode!(%{"scripts" => scripts}))

  defp write_raw(dir, text) do
    File.mkdir_p!(Path.join(dir, ".helyx"))
    File.write!(Path.join(dir, ".helyx/project.json"), text)
  end
end
