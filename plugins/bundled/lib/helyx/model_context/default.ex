defmodule Helyx.ModelContext.Default do
  @global_file ".helyx/AGENTS.md"
  @file_names ["AGENTS.override.md", "AGENTS.md", "CLAUDE.md"]
  @max_total_bytes 2 * Helyx.Text.max_bytes()
  @docs_root Path.expand("../../../../..", __DIR__)
  @max_value_bytes 4_096
  @docs_rule "You run in Helyx. Read these files only when the user asks about Helyx itself: its plugins, " <>
               "tools, providers, TUI, sessions, or compaction. Use your normal tools to read them."
  @docs_map [
    {"architecture and plugins",
     [
       "README.md",
       "docs/adr/0016-simplification-reset.md",
       "docs/adr/0005-one-project-for-bundled-plugins.md"
     ]},
    {"providers",
     [
       "docs/adr/0002-two-provider-kinds.md",
       "docs/features/one-provider-path.md",
       "docs/features/openai-compatible.md"
     ]},
    {"tools",
     [
       "docs/features/coding-agent.md",
       "docs/adr/0003-hands-process.md"
     ]},
    {"TUI and clients",
     [
       "docs/adr/0006-client-contract.md",
       "docs/features/wire-protocol.md",
       "docs/features/tui-session-switch.md"
     ]},
    {"sessions and hub",
     [
       "docs/features/session-lifecycle.md",
       "docs/features/session-list.md",
       "docs/features/hub.md",
       "docs/adr/0001-transcript-shape-and-session-file.md"
     ]},
    {"compaction", ["docs/features/harness-compaction.md"]},
    {"context files and this prompt",
     ["docs/features/context-files.md", "docs/features/agent-self-knowledge.md"]},
    {"skills", ["docs/features/skills.md"]}
  ]
  @docs_topics Enum.map_join(@docs_map, "\n", fn {topic, paths} ->
                 "- #{topic}: #{Enum.join(paths, ", ")}"
               end)

  @moduledoc """
  The default model context: a base prompt, the docs section, the session
  section, the skills section, and the context files, in that order. Each
  build reads the files again. `opts` can carry `:home` and `:docs_root`,
  for tests.

  The docs and session sections: `docs/features/agent-self-knowledge.md`.
  The skills section and the skills carried after a summary
  (`opts[:summary]`): `docs/features/skills.md`. The context files and
  their caps: `docs/features/context-files.md`. `user_text/2` expands the
  user command of a skill: `docs/features/skills.md`.
  """

  @behaviour Helyx.ModelContext

  @base_prompt "You are a coding agent. You work in the user's repository with the tools provided."

  @impl true
  def build(context, opts) do
    cwd = Path.expand(Keyword.fetch!(opts, :cwd))
    home = Path.expand(opts[:home] || System.user_home!())

    candidates = for dir <- folders(cwd), do: Enum.map(@file_names, &Path.join(dir, &1))

    files =
      [[Path.join(home, @global_file)] | candidates]
      |> Enum.flat_map(&first_regular/1)
      |> Enum.uniq_by(fn {_path, id} -> id end)

    root = opts[:docs_root] || @docs_root
    docs = if File.regular?(Path.join(root, "README.md")), do: [docs_section(root)], else: []
    sections = docs ++ [session_section(cwd, opts) | skills_section(context, cwd, home)]
    system = Enum.join([@base_prompt | sections] ++ nearest_within_cap(files), "\n\n")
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
    cwd = Path.expand(Keyword.fetch!(opts, :cwd))
    home = Path.expand(opts[:home] || System.user_home!())
    Helyx.Skills.expand(text, cwd, home) || text
  end

  defp docs_section(root) do
    """
    ## Helyx docs

    #{@docs_rule}

    #{line("Helyx root", root)}
    #{line("README", Path.join(root, "README.md"))}
    #{line("Feature docs", Path.join(root, "docs/features") <> "/")}
    #{line("Decisions", Path.join(root, "docs/adr") <> "/")}

    Topics, relative to the Helyx root:
    #{@docs_topics}\
    """
  end

  defp skills_section(context, cwd, home) do
    if Enum.any?(context.tools, &(&1.name == Helyx.Skills.tool())),
      do: List.wrap(Helyx.Skills.scan(cwd, home).catalog),
      else: []
  end

  defp session_section(cwd, opts) do
    """
    ## This session

    #{line("Working directory", cwd)}
    #{line("Model", Helyx.ModelRef.to_string(Keyword.fetch!(opts, :model)))}
    #{line("Session id", Keyword.fetch!(opts, :session_id))}
    #{line("Session directory", opts[:session_dir] || "not saved")}\
    """
  end

  # Cap first so `Text.cap/3` strips invalid UTF-8 before running the `/u` regex.
  defp line(label, value) do
    "#{label}: " <> String.replace(Helyx.Text.cap(value, @max_value_bytes, :head), ~r/\R/u, " ")
  end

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
