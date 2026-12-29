defmodule Helyx.Tool.Skill do
  @moduledoc """
  Loads reusable `SKILL.md` instruction packages by name.

  Skills are discovered from `.agents/skills/<name>/SKILL.md`, walking up from
  the session working directory to the git root and falling back to
  `~/.agents/skills/<name>/SKILL.md` (project-local entries win). Each file
  starts with YAML frontmatter (`name`, `description`). When registered,
  `Helyx.ModelContext.Builder` appends a bounded catalog to the system prompt,
  users can invoke `/<name> [args]` inline, and models can load skills on
  demand via this tool. If the session transcript already contains the skill,
  returns a short reminder instead (`Helyx.Tool.transcript/0`).
  """

  @behaviour Helyx.Tool

  alias Helyx.Skills
  alias Helyx.Tool.Args

  @max_echo_bytes 64

  @impl true
  def name, do: Skills.tool()

  @impl true
  def description do
    "Load a skill by its name, from the skills list in the system prompt. Returns its " <>
      "instructions and its folder; relative paths in it resolve against that folder."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "name" => %{"type" => "string", "description" => "The name of the skill"}
      },
      "required" => ["name"]
    }
  end

  @impl true
  def run(args, cwd) do
    with {:ok, args} <- Args.check(args, parameters()) do
      name = args["name"]
      found(Skills.find(Skills.scan(cwd), name), name)
    end
  end

  defp found(nil, name) do
    {:error,
     "unknown skill: #{Helyx.Text.cap(name, @max_echo_bytes, :head)}; " <>
       "the skills are listed in the system prompt"}
  end

  defp found(skill, name) do
    if Skills.loaded?(Helyx.Tool.transcript(), name),
      do: {:ok, Skills.note(skill)},
      else: {:ok, Skills.text(skill)}
  end
end
