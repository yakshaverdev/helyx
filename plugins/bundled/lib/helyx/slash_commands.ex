defmodule Helyx.SlashCommands do
  @moduledoc false
  # Discovers slash commands and skills for composer `/` autocomplete.
  #
  # Combines:
  # 1. Shared `.agents/skills` (via `Helyx.Skills`, or `~/.agents/skills` when no `cwd`)
  # 2. Provider-specific disk commands and skills (Claude Code, OpenCode, Antigravity)
  # 3. Runtime commands advertised by connected harnesses (`system.init` / ACP
  #    `available_commands_update`), cached per `{core, provider, cwd}` here.

  alias Helyx.Skills
  alias Helyx.Skills.Frontmatter

  @cache_key :slash_commands_cache
  @max_cache_entries 64
  @max_commands 200
  @max_entries 500
  @max_depth 4
  @max_file_bytes 65_536
  @max_frontmatter_bytes 8_192
  @max_description_bytes 200
  @max_hint_bytes 128
  @name_rule ~r/\A[A-Za-z0-9][A-Za-z0-9._:-]{0,63}\z/

  @type command :: %{
          required(String.t()) => String.t()
        }

  @spec list(Helyx.Core.name() | nil, String.t() | nil, keyword()) :: [command()]
  def list(core, cwd, opts \\ []) do
    provider = Keyword.get(opts, :provider)
    home = Keyword.get(opts, :home, System.user_home!()) |> Path.expand()
    expanded_cwd = if is_binary(cwd), do: Path.expand(cwd), else: nil

    shared = shared_skills(expanded_cwd, home)
    provider_entries = provider_disk(provider, expanded_cwd, home)
    runtime = runtime_commands(core, provider, expanded_cwd)

    (shared ++ provider_entries ++ runtime)
    |> merge_commands()
    |> Enum.sort_by(& &1["name"])
    |> Enum.take(@max_commands)
  end

  @spec record(Helyx.Core.name() | nil, String.t(), String.t(), [term()]) :: :ok
  def record(nil, _provider, _cwd, _raw), do: :ok

  def record(core, provider, cwd, raw)
      when is_atom(core) and core != nil and is_binary(provider) and is_binary(cwd) and
             is_list(raw) do
    entries =
      raw
      |> Enum.take(@max_commands * 2)
      |> Enum.flat_map(&normalize_runtime/1)
      |> merge_commands()
      |> Enum.take(@max_commands)

    put_cache(core, {provider, Path.expand(cwd)}, entries)
  end

  def record(_core, _provider, _cwd, _raw), do: :ok

  @doc false
  @spec cached(Helyx.Core.name() | nil, String.t() | nil, String.t() | nil) :: [command()]
  def cached(core, provider, cwd)
      when is_atom(core) and core != nil and is_binary(provider) and is_binary(cwd) do
    case Application.get_env(:helyx_plugins, @cache_key) do
      %{^core => {_keys, map}} -> Map.get(map, {provider, Path.expand(cwd)}, [])
      _ -> []
    end
  end

  def cached(_core, _provider, _cwd), do: []

  defp put_cache(core, key, entries) do
    :global.trans(
      {{__MODULE__, :cache}, self()},
      fn ->
        cache = Application.get_env(:helyx_plugins, @cache_key, %{})
        {keys, map} = Map.get(cache, core, {[], %{}})
        keys = [key | Enum.reject(keys, &(&1 == key))]
        {kept, dropped} = Enum.split(keys, @max_cache_entries)
        map = map |> Map.put(key, entries) |> Map.drop(dropped)
        Application.put_env(:helyx_plugins, @cache_key, Map.put(cache, core, {kept, map}))
      end,
      [node()]
    )

    :ok
  end

  defp runtime_commands(core, provider, cwd), do: cached(core, provider, cwd)

  defp shared_skills(cwd, home) do
    dirs = scoped_dirs(cwd, ".agents/skills", Path.join(home, ".agents/skills"))
    {entries, _left} = scan_skill_dirs(dirs, @max_entries, &read_shared_skill/2)
    entries
  end

  defp provider_disk("claude-code", cwd, home) do
    skill_dirs = scoped_dirs(cwd, ".claude/skills", Path.join(home, ".claude/skills"))
    cmd_dirs = scoped_dirs(cwd, ".claude/commands", Path.join(home, ".claude/commands"))
    scan_provider(cmd_dirs, :nested, skill_dirs)
  end

  defp provider_disk("opencode", cwd, home) do
    cmd_dirs =
      scoped_dirs(cwd, ".opencode/commands", Path.join(home, ".config/opencode/commands")) ++
        scoped_dirs(cwd, ".opencode/command", Path.join(home, ".config/opencode/command"))

    skill_dirs =
      scoped_dirs(cwd, ".opencode/skills", Path.join(home, ".config/opencode/skills")) ++
        scoped_dirs(cwd, ".claude/skills", Path.join(home, ".claude/skills"))

    scan_provider(cmd_dirs, :nested, skill_dirs)
  end

  defp provider_disk("antigravity", _cwd, home) do
    {entries, _left} =
      scan_skill_dirs(
        Skills.existing_dirs([Path.join(home, ".gemini/config/skills")]),
        @max_entries
      )

    entries
  end

  defp provider_disk(_other, _cwd, _home), do: []

  defp scan_provider(cmd_dirs, mode, skill_dirs) do
    {cmds, left} = scan_command_dirs(cmd_dirs, mode, @max_entries)
    {skills, _left} = scan_skill_dirs(skill_dirs, left)
    Enum.take(cmds ++ skills, @max_commands)
  end

  defp scoped_dirs(cwd, rel, user_dir), do: Skills.scoped_dirs(cwd, rel, user_dir)

  defp scan_skill_dirs(dirs, budget, reader \\ &read_skill/2)
  defp scan_skill_dirs(_dirs, left, _reader) when left <= 0, do: {[], 0}

  defp scan_skill_dirs(dirs, budget, reader) do
    {entries, left} =
      Enum.reduce_while(dirs, {[], budget}, fn dir, {acc, left} ->
        {found, next_left} = skill_entries(dir, left, reader)
        acc = acc ++ found

        if next_left <= 0 or length(acc) >= @max_commands,
          do: {:halt, {acc, max(next_left, 0)}},
          else: {:cont, {acc, next_left}}
      end)

    {Enum.take(entries, @max_commands), left}
  end

  defp skill_entries(folder, left, reader) do
    case File.ls(folder) do
      {:ok, names} ->
        batch = names |> Enum.sort() |> Enum.take(left)
        found = Enum.flat_map(batch, &reader.(Path.join(folder, &1), &1))
        {found, max(left - length(batch), 0)}

      _ ->
        {[], left}
    end
  end

  defp read_shared_skill(dir, _folder_name) do
    case Skills.read_skill(dir, max_bytes: @max_frontmatter_bytes) do
      {:ok, skill} ->
        [entry(skill.name, clean_text(skill.description, @max_description_bytes), nil, "skill")]

      _ ->
        []
    end
  end

  defp read_skill(dir, folder_name) do
    case Helyx.Text.read_file(Path.join(dir, "SKILL.md"), @max_file_bytes) do
      {:ok, content} ->
        {name, desc, hint} = skill_meta(content, folder_name)
        if valid_name?(name), do: [entry(name, desc, hint, "skill")], else: []

      _ ->
        []
    end
  end

  defp skill_meta(content, fallback_name) do
    case read_frontmatter(content) do
      {:ok, map} ->
        name = clean_name(map["name"]) || clean_name(fallback_name)
        {name, clean_text(map["description"], @max_description_bytes), extract_hint(map)}

      {:error, _} ->
        {clean_name(fallback_name), "", nil}
    end
  end

  defp scan_command_dirs(dirs, mode, budget) do
    {entries, left} =
      Enum.reduce_while(dirs, {[], budget}, fn dir, {acc, left} ->
        {found, next_left} = walk_commands(dir, [], mode, 0, left)
        acc = acc ++ found

        if next_left <= 0 or length(acc) >= @max_commands,
          do: {:halt, {acc, max(next_left, 0)}},
          else: {:cont, {acc, next_left}}
      end)

    {Enum.take(entries, @max_commands), left}
  end

  defp walk_commands(_dir, _prefix, _mode, depth, left) when depth > @max_depth,
    do: {[], max(left, 0)}

  defp walk_commands(_dir, _prefix, _mode, _depth, left) when left <= 0,
    do: {[], 0}

  defp walk_commands(dir, prefix, mode, depth, left) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.sort()
        |> Enum.reduce_while({[], left}, &walk_entry(&1, &2, dir, prefix, mode, depth))

      _ ->
        {[], left}
    end
  end

  defp walk_entry(_name, {acc, rem_left}, _dir, _prefix, _mode, _depth) when rem_left <= 0,
    do: {:halt, {acc, 0}}

  defp walk_entry(name, {acc, rem_left}, dir, prefix, mode, depth) do
    path = Path.join(dir, name)
    {found, next_left} = handle_command_path(path, name, prefix, mode, depth, rem_left - 1)
    {:cont, {acc ++ found, next_left}}
  end

  defp handle_command_path(path, name, prefix, mode, depth, left) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} ->
        if String.ends_with?(name, ".md") do
          stem = String.trim_trailing(name, ".md")
          cmd_name = Enum.join(prefix ++ [stem], ":")
          {read_command(path, cmd_name), left}
        else
          {[], left}
        end

      {:ok, %File.Stat{type: :directory}} when mode == :nested ->
        walk_commands(path, prefix ++ [name], mode, depth + 1, left)

      _ ->
        {[], left}
    end
  end

  defp read_command(path, cmd_name) do
    with true <- valid_name?(cmd_name),
         {:ok, content} <- Helyx.Text.read_file(path, @max_file_bytes) do
      {desc, hint} = command_meta(content)
      [entry(cmd_name, desc, hint, "command")]
    else
      _ -> []
    end
  end

  defp command_meta(content) do
    case read_frontmatter(content) do
      {:ok, map} -> {clean_text(map["description"], @max_description_bytes), extract_hint(map)}
      {:error, _} -> {"", nil}
    end
  end

  defp read_frontmatter(content) do
    content
    |> quote_bracket_hint()
    |> Frontmatter.read_map(max_bytes: @max_frontmatter_bytes)
  end

  # Command and skill files commonly write `argument-hint: [message]` or `[pr] [priority]`
  # unquoted, which YAML otherwise parses as a sequence or rejects as invalid.
  defp quote_bracket_hint(content) do
    Regex.replace(
      ~r/^([ \t]*argument[-_]hint[ \t]*:[ \t]*)(\[[^\r\n]*)(?=\r?$)/m,
      content,
      fn _, prefix, value -> prefix <> JSON.encode!(String.trim(value)) end
    )
  end

  defp extract_hint(map) do
    nested =
      case map["input"] do
        %{"hint" => hint} -> hint
        _ -> nil
      end

    raw = nested || map["argument-hint"] || map["argument_hint"] || map["hint"]

    case clean_text(raw, @max_hint_bytes) do
      "" -> nil
      hint -> hint
    end
  end

  defp normalize_runtime(name) when is_binary(name) do
    case clean_name(name) do
      nil -> []
      clean -> [entry(clean, "", nil, "harness")]
    end
  end

  defp normalize_runtime(%{"name" => name} = map) when is_binary(name) do
    case clean_name(name) do
      nil ->
        []

      clean ->
        desc = clean_text(map["description"], @max_description_bytes)
        [entry(clean, desc, extract_hint(map), "harness")]
    end
  end

  defp normalize_runtime(_other), do: []

  defp merge_commands(entries) do
    entries
    |> Enum.reduce(%{}, fn item, acc ->
      key = String.downcase(item["name"])

      Map.update(acc, key, item, fn existing ->
        existing
        |> fill_missing("description", item["description"])
        |> fill_missing("hint", item["hint"])
      end)
    end)
    |> Map.values()
  end

  defp fill_missing(existing, _field, value) when value in [nil, ""], do: existing

  defp fill_missing(existing, field, value) do
    if existing[field] in [nil, ""], do: Map.put(existing, field, value), else: existing
  end

  defp entry(name, description, nil, source),
    do: %{"name" => name, "description" => description, "source" => source}

  defp entry(name, description, hint, source),
    do: %{"name" => name, "description" => description, "hint" => hint, "source" => source}

  defp clean_name(raw) when is_binary(raw) do
    trimmed = raw |> String.trim() |> String.trim_leading("/")
    if valid_name?(trimmed), do: trimmed, else: nil
  end

  defp clean_name(_other), do: nil

  defp valid_name?(name) when is_binary(name),
    do: Regex.match?(@name_rule, name) and not String.contains?(name, "..")

  defp valid_name?(_), do: false

  defp clean_text(raw, max_bytes) when is_binary(raw) do
    raw
    |> String.replace(~r/[\r\n\t]+/u, " ")
    |> String.trim()
    |> Helyx.Text.cap(max_bytes, :head)
  end

  defp clean_text(_other, _max_bytes), do: ""
end
