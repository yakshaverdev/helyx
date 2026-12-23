defmodule Helyx.ModelContext.Default do
  @global_file ".helyx/AGENTS.md"
  @file_names ["AGENTS.override.md", "AGENTS.md", "CLAUDE.md"]
  @max_total_bytes 2 * Helyx.Text.max_bytes()
  @max_value_bytes 4_096

  @moduledoc """
  Builds the base prompt, optional docs, session, skills, and context files
  in that order. Each build reads the files again.

  Set `:base_prompt` to replace the assistant prompt. To include docs, pass
  `:docs_root` with a regular README.md and `:docs_map` with ordered
  `{topic, paths}` pairs. The options `:docs_heading`, `:docs_root_label`,
  and `:docs_rule` customize the section.

  The skills section and the skills carried after a summary
  (`opts[:summary]`): `docs/features/skills.md`. The context files and
  their caps: `docs/features/context-files.md`. `user_text/2` expands the
  user command of a skill: `docs/features/skills.md`.
  """

  @behaviour Helyx.ModelContext

  @base_prompt "You are a helpful assistant. Work with the tools provided."

  @impl true
  def build(context, opts) do
    cwd = if dir = opts[:cwd], do: Path.expand(dir)
    home = Path.expand(opts[:home] || System.user_home!())

    candidates = for dir <- folders(cwd), do: Enum.map(@file_names, &Path.join(dir, &1))

    files =
      [[Path.join(home, @global_file)] | candidates]
      |> Enum.flat_map(&first_regular/1)
      |> Enum.uniq_by(fn {_path, id} -> id end)

    base_prompt = Keyword.get(opts, :base_prompt, @base_prompt)

    sections =
      docs_section(opts) ++ [session_section(cwd, opts) | skills_section(context, cwd, home)]

    system = Enum.join([base_prompt | sections] ++ nearest_within_cap(files), "\n\n")
    %{context | system: system, messages: carry_skills(context.messages, opts[:summary])}
  end

  defp carry_skills(messages, nil), do: messages

  defp carry_skills(messages, summary) do
    kept = Helyx.Summary.kept(messages, summary)
    {before, kept} = Enum.split(messages, length(messages) - length(kept))

    case Helyx.Skills.carried(before, kept) do
      nil -> messages
      text -> before ++ [Helyx.Message.user(text) | kept]
    end
  end

  @impl true
  def user_text(text, opts) do
    cwd = if dir = opts[:cwd], do: Path.expand(dir)
    home = Path.expand(opts[:home] || System.user_home!())
    Helyx.Skills.expand(text, cwd, home) || text
  end

  defp docs_section(opts) do
    with root when is_binary(root) <- opts[:docs_root],
         [_ | _] = topics <- opts[:docs_map],
         true <- File.regular?(Path.join(root, "README.md")) do
      heading = Keyword.get(opts, :docs_heading, "Docs")
      label = Keyword.get(opts, :docs_root_label, "Docs root")

      paths = """
      #{line(label, root)}
      #{line("README", Path.join(root, "README.md"))}
      #{line("Feature docs", Path.join(root, "docs/features") <> "/")}
      #{line("Decisions", Path.join(root, "docs/adr") <> "/")}\
      """

      entries =
        Enum.map_join(topics, "\n", fn {topic, files} ->
          "- #{topic}: #{Enum.join(files, ", ")}"
        end)

      parts = [
        "## #{heading}",
        opts[:docs_rule],
        paths,
        "Topics, relative to the #{label}:\n#{entries}"
      ]

      [Enum.join(Enum.reject(parts, &is_nil/1), "\n\n")]
    else
      _ -> []
    end
  end

  defp skills_section(context, cwd, home) do
    if Enum.any?(context.tools, &(&1.name == Helyx.Skills.tool())),
      do: List.wrap(Helyx.Skills.scan(cwd, home).catalog),
      else: []
  end

  defp session_section(cwd, opts) do
    lines =
      [
        if(cwd, do: line("Working directory", cwd)),
        line("Model", Helyx.ModelRef.to_string(Keyword.fetch!(opts, :model))),
        line("Session id", Keyword.fetch!(opts, :session_id)),
        line("Session directory", opts[:session_dir] || "not saved")
      ]
      |> Enum.reject(&is_nil/1)

    "## This session\n\n" <> Enum.join(lines, "\n")
  end

  # Cap first so `Text.cap/3` strips invalid UTF-8 before running the `/u` regex.
  defp line(label, value) do
    "#{label}: " <> String.replace(Helyx.Text.cap(value, @max_value_bytes, :head), ~r/\R/u, " ")
  end

  defp folders(nil), do: []

  defp folders(cwd) do
    [root | below] = Path.split(cwd)
    [root | Enum.scan(below, root, &Path.join(&2, &1))]
  end

  defp first_regular(paths) do
    Enum.find_value(paths, [], fn path ->
      case File.stat(path) do
        {:ok, %File.Stat{type: :regular} = stat} -> [{path, {stat.major_device, stat.inode}}]
        _ -> nil
      end
    end)
  end

  defp nearest_within_cap(files) do
    files
    |> Enum.reverse()
    |> Stream.flat_map(fn {path, _id} ->
      for {:ok, content} <- [Helyx.Text.read_file(path)],
          do: "## #{path}\n\n#{Helyx.Text.truncate(content, :head)}"
    end)
    |> Enum.reduce_while({[], @max_total_bytes}, fn section, {kept, left} ->
      cost = byte_size(section) + 2

      if cost <= left,
        do: {:cont, {[section | kept], left - cost}},
        else: {:halt, {kept, left}}
    end)
    |> elem(0)
  end
end
