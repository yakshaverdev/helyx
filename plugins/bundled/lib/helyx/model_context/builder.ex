defmodule Helyx.ModelContext.Builder do
  @moduledoc false
  # Shared prompt builder used by `Helyx.ModelContext.Default` and
  # `Helyx.ModelContext.Product` without direct plugin-to-plugin coupling.

  @global_file ".helyx/AGENTS.md"
  @file_names ["AGENTS.override.md", "AGENTS.md", "CLAUDE.md"]
  @max_total_bytes 2 * Helyx.Text.max_bytes()
  @max_value_bytes 4_096
  @base_prompt "You are a helpful assistant. Work with the tools provided."

  def default_base_prompt, do: @base_prompt

  def build(context, opts) do
    cwd = if dir = opts[:cwd], do: Path.expand(dir)
    home = Path.expand(opts[:home] || System.user_home!())

    candidates = for dir <- folders(cwd), do: Enum.map(@file_names, &Path.join(dir, &1))

    files =
      [[Path.join(home, @global_file)] | candidates]
      |> Enum.flat_map(&first_regular/1)
      |> Enum.uniq_by(fn {_path, id} -> id end)

    base_prompt = Keyword.get(opts, :base_prompt, @base_prompt)

    # Order static workspace context first so multiple sessions in the same workspace
    # share the cached prefix, followed by session-specific metadata as a separate block.
    static_sections =
      ([base_prompt | docs_section(opts)] ++
         nearest_within_cap(files) ++ skills_section(context, cwd, home))
      |> Enum.reject(&(is_nil(&1) or &1 == ""))

    static_block = Enum.join(static_sections, "\n\n")
    session_block = session_section(cwd, opts)
    system = Enum.reject([static_block, session_block], &(&1 == ""))

    %{
      context
      | system: system,
        messages: carry_skills(context.messages, opts[:summary])
    }
  end

  def user_text(text, opts) do
    cwd = if dir = opts[:cwd], do: Path.expand(dir)
    home = Path.expand(opts[:home] || System.user_home!())
    Helyx.Skills.expand(text, cwd, home) || text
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

  defp docs_section(opts) do
    with root when is_binary(root) <- opts[:docs_root],
         [_ | _] = topics <- opts[:docs_map],
         true <- File.regular?(Path.join(root, "README.md")) do
      heading = Keyword.get(opts, :docs_heading, "Docs")
      label = Keyword.get(opts, :docs_root_label, "Docs root")

      paths = """
      #{line(label, root)}
      #{line("README", Path.join(root, "README.md"))}
      #{line("Docs", Path.join(root, "docs") <> "/")}\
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
