defmodule Helyx.ProjectConfigTest do
  # `Helyx.ProjectConfig` (`docs/features/worktree-sessions.md`).
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Helyx.ProjectConfig
  alias Helyx.ProjectConfig.Script

  test "a missing file gives no scripts", %{tmp_dir: dir} do
    assert ProjectConfig.load(dir) == {:ok, %ProjectConfig{scripts: []}}
  end

  test "it reads the scripts in order with their flags", %{tmp_dir: dir} do
    write(dir, %{
      "scripts" => [
        %{
          "id" => "deps",
          "name" => "Deps",
          "command" => "mix deps.get",
          "runOnWorktreeCreate" => true
        },
        %{
          "id" => "dev",
          "name" => "Dev",
          "command" => "mix phx.server",
          "stopOnSettle" => true,
          "previewUrl" => "http://localhost:4000",
          "icon" => "play"
        }
      ]
    })

    assert {:ok, %ProjectConfig{scripts: [deps, dev]}} = ProjectConfig.load(dir)

    assert deps == %Script{
             id: "deps",
             name: "Deps",
             command: "mix deps.get",
             run_on_worktree_create: true
           }

    assert %Script{id: "dev", stop_on_settle: true, run_on_settle: false} = dev
    assert dev.preview_url == "http://localhost:4000"
  end

  test "invalid JSON, invalid UTF-8, and a non-object are refused", %{tmp_dir: dir} do
    for text <- ["{", <<"{\"scripts\": [\"", 0xFF, "\"]}">>, "[]"] do
      write_raw(dir, text)
      assert {:error, reason} = ProjectConfig.load(dir)
      assert reason =~ "project.json"
    end
  end

  test "a file over the byte bound is refused", %{tmp_dir: dir} do
    write_raw(dir, ~s({"pad": "#{String.duplicate("a", ProjectConfig.max_bytes())}"}))
    assert {:error, reason} = ProjectConfig.load(dir)
    assert reason =~ "over #{ProjectConfig.max_bytes()} bytes"
  end

  test "more scripts than the bound are refused", %{tmp_dir: dir} do
    script = %{"id" => "a", "name" => "a", "command" => "true"}
    write(dir, %{"scripts" => List.duplicate(script, ProjectConfig.max_scripts())})
    assert {:ok, _config} = ProjectConfig.load(dir)

    write(dir, %{"scripts" => List.duplicate(script, ProjectConfig.max_scripts() + 1)})
    assert {:error, reason} = ProjectConfig.load(dir)
    assert reason =~ "over #{ProjectConfig.max_scripts()} scripts"
  end

  test "a script of the wrong shape is refused", %{tmp_dir: dir} do
    for script <- [
          %{"id" => "a", "name" => "a"},
          %{"id" => 1, "name" => "a", "command" => "true"},
          %{"id" => "a", "name" => "a", "command" => "true", "runOnSettle" => "yes"},
          %{"id" => "a", "name" => "a", "command" => "true", "previewUrl" => 1}
        ] do
      write(dir, %{"scripts" => [script]})
      assert {:error, reason} = ProjectConfig.load(dir)
      assert reason =~ "script 0"
    end
  end

  test "settle hooks run in order and stop at the first failure", %{tmp_dir: dir} do
    write(dir, %{
      "scripts" => [
        %{"id" => "one", "name" => "One", "command" => "echo one >> log", "runOnSettle" => true},
        %{"id" => "skip", "name" => "Skip", "command" => "echo skip >> log"},
        %{
          "id" => "two",
          "name" => "Two",
          "command" => "echo two >> log; echo done",
          "runOnSettle" => true
        }
      ]
    })

    assert {:ok, out} = ProjectConfig.run_settle_hooks(dir)
    assert out =~ "done"
    assert File.read!(Path.join(dir, "log")) == "one\ntwo\n"

    write(dir, %{
      "scripts" => [
        %{
          "id" => "bad",
          "name" => "Bad",
          "command" => "echo boom; exit 4",
          "runOnSettle" => true
        },
        %{"id" => "after", "name" => "After", "command" => "touch after", "runOnSettle" => true}
      ]
    })

    assert {:error, reason} = ProjectConfig.run_settle_hooks(dir)
    assert reason =~ "bad"
    assert reason =~ "exit status 4"
    assert reason =~ "boom"
    refute File.exists?(Path.join(dir, "after"))
  end

  test "no settle hooks give nil", %{tmp_dir: dir} do
    assert ProjectConfig.run_settle_hooks(dir) == {:ok, nil}
  end

  test "a settle hook past the deadline is released", %{tmp_dir: dir} do
    write(dir, %{
      "scripts" => [
        %{"id" => "slow", "name" => "Slow", "command" => "sleep 30", "runOnSettle" => true}
      ]
    })

    assert {:error, reason} = ProjectConfig.run_settle_hooks(dir, settle_ms: 2_000)
    assert reason =~ "the group was released"
  end

  defp write(dir, value), do: write_raw(dir, JSON.encode!(value))

  defp write_raw(dir, text) do
    File.mkdir_p!(Path.join(dir, ".helyx"))
    File.write!(Path.join(dir, ".helyx/project.json"), text)
  end
end
