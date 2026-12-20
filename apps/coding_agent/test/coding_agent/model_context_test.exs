defmodule CodingAgent.ModelContextTest do
  use ExUnit.Case, async: true

  alias CodingAgent.ModelContext

  @moduletag :tmp_dir

  defp system(dir, opts \\ []) do
    model = %Helyx.ModelRef{provider: "fake", model: "m1"}
    opts = [cwd: dir, home: dir, model: model, session_id: "s1"] ++ opts
    ModelContext.build(%Helyx.Context{}, opts).system
  end

  test "the coding agent registers its prompt and docs", %{tmp_dir: dir} do
    assert ModelContext in CodingAgent.plugins()
    prompt = "You are a coding agent. You work in the user's repository with the tools provided."
    assert String.starts_with?(system(dir), prompt <> "\n\n## Helyx docs\n\nYou run in Helyx.")
    refute system(dir, docs_root: dir) =~ "## Helyx docs"
    File.write!(Path.join(dir, "README.md"), "")
    assert system(dir, docs_root: dir) =~ "Helyx root: #{dir}\nREADME: #{dir}/README.md"
  end

  test "every file of the docs map exists at the default root", %{tmp_dir: dir} do
    system = system(dir)
    [_, section] = Regex.run(~r/## Helyx docs\n(.*)\n\n## This session/s, system)
    [_, root] = Regex.run(~r/Helyx root: (.+)\n/, section)
    paths = Regex.scan(~r/(?:README|docs\/[\w\/.-]+)\.md/, section) |> List.flatten()

    assert paths != []
    assert "docs/adr/0016-simplification-reset.md" in paths
    for path <- paths, do: assert(File.regular?(Path.join(root, path)), path)
  end

  # `Helyx.Store` stores the prompt up to its entry cap
  # (docs/features/turn-record.md, "Bounds"): the coding prompt must stay
  # under it. The prompt with no context file and no skills section holds
  # the fixed text and the value lines as they are here; each of its 8
  # value lines is counted again at its cap of 4,096 bytes, and the two
  # capped parts are added with 64 bytes of separators.
  test "the largest prompt stays under the cap of the store entry", %{tmp_dir: dir} do
    fixed = byte_size(system(dir))

    largest =
      fixed + 8 * 4_096 + Helyx.Skills.max_catalog_bytes() + 2 * Helyx.Text.max_bytes() + 64

    assert largest < Helyx.Store.max_system_bytes()
  end

  test "user_text expands a local skill with its arguments", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, ".git"))
    folder = Path.join(dir, ".agents/skills/ship")
    File.mkdir_p!(folder)

    File.write!(
      Path.join(folder, "SKILL.md"),
      "---\nname: ship\ndescription: Ship it.\n---\nDo it.\n"
    )

    [skill] = Helyx.Skills.scan(dir, dir).skills

    assert ModelContext.user_text("/ship 730", cwd: dir, home: dir) ==
             Helyx.Skills.text(skill) <> "\n\n730"
  end
end
