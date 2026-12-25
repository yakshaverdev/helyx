defmodule Helyx.Skills do
  @moduledoc false

  defmodule Skill do
    @moduledoc false
    @enforce_keys [:name, :description, :folder, :content]
    defstruct [:name, :description, :folder, :content]

    @type t :: %__MODULE__{
            name: String.t(),
            description: String.t(),
            folder: String.t(),
            content: String.t()
          }
  end

  @folder ".agents/skills"
  @tool "skill"
  @max_skills 200
  @max_file_bytes 65_536
  @max_catalog_bytes 16_384
  @max_name_chars 64
  @max_description_chars 1_024
  # Cap folder path so load text stays under `max_result_bytes` and Hands never strips the `<skill>` header.
  @max_folder_bytes 4_096
  @max_notice_bytes 1_024
  @max_carried 5
  @max_carried_bytes 32_768
  @carried_intro "These skills were loaded before the summary above, newest first. " <>
                   "Follow each one as before."
  @name_rule ~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/
  @catalog_heading "## Skills\n\n" <>
                     "Each skill below is a folder of instructions for one kind of task. " <>
                     "When a task matches a skill, load it with the skill tool before you start, " <>
                     "and follow it."

  if Helyx.Text.max_bytes() + 257 + 2 * (@max_name_chars + 20) + @max_folder_bytes + 80 >
       Helyx.Message.max_result_bytes(),
     do: raise("the skill load text does not fit Helyx.Message.max_result_bytes/0")

  @type scan :: %{skills: [Skill.t()], catalog: String.t() | nil, notices: [String.t()]}

  def tool, do: @tool
  def max_catalog_bytes, do: @max_catalog_bytes

  @spec scan(String.t() | nil, String.t()) :: scan()
  def scan(cwd, home \\ System.user_home!()) do
    expanded_cwd = if is_binary(cwd), do: Path.expand(cwd), else: nil
    {candidates, rest} = expanded_cwd |> folders(Path.expand(home)) |> candidates()
    {skills, notices} = Enum.reduce(candidates, {[], []}, &take/2)
    {kept, catalog} = skills |> Enum.reverse() |> catalog()
    cut = length(skills) - length(kept)

    notices =
      Enum.reverse(notices) ++
        for(
          {true, text} <- [
            {rest > 0, "#{rest} more skill folders were not read: at most #{@max_skills}"},
            {cut > 0,
             "#{cut} skills were left out: the skill list has at most #{@max_catalog_bytes} bytes"}
          ],
          do: text
        )

    %{
      skills: kept,
      catalog: catalog,
      notices: for(text <- notices, do: Helyx.Text.cap(text, @max_notice_bytes, :head))
    }
  end

  defp take(dir, {skills, notices}) do
    name = Path.basename(dir)

    case Enum.find(skills, &(&1.name == name)) do
      %Skill{} = winner ->
        {skills, ["skill #{dir} is hidden by #{winner.folder}" | notices]}

      nil ->
        case read(dir) do
          {:ok, skill} -> {[skill | skills], notices}
          {:error, why} -> {skills, ["skill #{dir} is not loaded: #{why}" | notices]}
        end
    end
  end

  defp folders(cwd, home), do: scoped_dirs(cwd, @folder, Path.join(home, @folder))

  # Deduplicate by `(major_device, inode)` while keeping `user_dir` last in precedence.
  @doc false
  @spec scoped_dirs(String.t() | nil, String.t(), String.t()) :: [String.t()]
  def scoped_dirs(nil, _rel, user_dir), do: existing_dirs([user_dir])

  def scoped_dirs(cwd, rel, user_dir) do
    user_id = dir_id(user_dir)

    for(dir <- up_to_root(cwd), do: Path.join(dir, rel))
    |> Enum.map(&{&1, dir_id(&1)})
    |> Enum.reject(fn {_path, id} -> id in [nil, user_id] end)
    |> Enum.concat(if user_id, do: [{user_dir, user_id}], else: [])
    |> Enum.uniq_by(&elem(&1, 1))
    |> Enum.map(&elem(&1, 0))
  end

  @doc false
  @spec existing_dirs([String.t()]) :: [String.t()]
  def existing_dirs(paths) do
    paths
    |> Enum.map(&{&1, dir_id(&1)})
    |> Enum.reject(&is_nil(elem(&1, 1)))
    |> Enum.uniq_by(&elem(&1, 1))
    |> Enum.map(&elem(&1, 0))
  end

  # Use `lstat` because a git worktree's `.git` is a regular file, not a directory.
  defp up_to_root(dir) do
    parent = Path.dirname(dir)

    if parent == dir or match?({:ok, _}, File.lstat(Path.join(dir, ".git"))),
      do: [dir],
      else: [dir | up_to_root(parent)]
  end

  defp dir_id(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :directory} = stat} -> {stat.major_device, stat.inode}
      _ -> nil
    end
  end

  defp candidates(folders) do
    all =
      for folder <- folders,
          {:ok, names} <- [File.ls(folder)],
          name <- Enum.sort(names),
          dir = Path.join(folder, name),
          match?({:ok, _}, File.stat(Path.join(dir, "SKILL.md"))),
          do: dir

    {Enum.take(all, @max_skills), max(length(all) - @max_skills, 0)}
  end

  @doc false
  def read_skill(dir, opts \\ []), do: read(dir, opts)

  defp read(dir, opts \\ []) do
    with {:ok, content} <- Helyx.Text.read_file(Path.join(dir, "SKILL.md"), @max_file_bytes),
         {:ok, keys} <- Helyx.Skills.Frontmatter.read(content, opts),
         {:ok, name, description} <- fields(keys, Path.basename(dir)) do
      {:ok, %Skill{name: name, description: description, folder: dir, content: content}}
    end
  end

  defp fields(%{"name" => name, "description" => description}, folder_name) do
    cond do
      String.length(name) > @max_name_chars or not Regex.match?(@name_rule, name) ->
        {:error, "the name must be 1 to #{@max_name_chars} of a-z, 0-9, and single inner hyphens"}

      name != folder_name ->
        {:error, "the name #{name} is not the folder name"}

      description == "" ->
        {:error, "the frontmatter has no description string"}

      length(String.codepoints(description)) > @max_description_chars ->
        {:error, "the description is over #{@max_description_chars} characters"}

      true ->
        {:ok, name, description}
    end
  end

  defp catalog(skills) do
    {kept, lines, _left} =
      Enum.reduce_while(skills, {[], [], @max_catalog_bytes - byte_size(@catalog_heading) - 1}, fn
        skill, {kept, lines, left} ->
          line = "\n- #{skill.name}: " <> String.replace(skill.description, ~r/\R/u, " ")

          if byte_size(line) <= left,
            do: {:cont, {[skill | kept], [line | lines], left - byte_size(line)}},
            else: {:halt, {kept, lines, left}}
      end)

    case kept do
      [] ->
        {[], nil}

      _ ->
        {Enum.reverse(kept), IO.iodata_to_binary([@catalog_heading, "\n" | Enum.reverse(lines)])}
    end
  end

  @spec text(Skill.t()) :: String.t()
  def text(%Skill{} = skill) do
    folder = Helyx.Text.cap(skill.folder, @max_folder_bytes, :head)

    """
    <skill name="#{skill.name}">
    Folder: #{folder} (relative paths in this skill resolve against it)

    #{Helyx.Text.truncate(skill.content, :head)}
    </skill>\
    """
  end

  @spec note(Skill.t()) :: String.t()
  def note(%Skill{} = skill) do
    "The skill #{skill.name} is already loaded in this session: follow the text of the earlier load. " <>
      "If that text is no longer in your context, read #{Path.join(skill.folder, "SKILL.md")}."
  end

  @spec loaded?([Helyx.Message.t()], String.t()) :: boolean()
  def loaded?(messages, name), do: Enum.any?(messages, &(load_name(&1) == [name]))

  @spec carried([Helyx.Message.t()], [Helyx.Message.t()]) :: String.t() | nil
  def carried(before, kept) do
    loads =
      for(message <- Enum.reverse(before), name <- load_name(message), do: {name, message})
      |> Enum.uniq_by(fn {name, _message} -> name end)

    kept_names = MapSet.new(Enum.flat_map(kept, &load_name/1))

    {bodies, lines, _left} =
      loads
      |> Enum.reject(fn {name, _message} -> name in kept_names end)
      |> Enum.reduce_while({[], [], @max_carried_bytes - byte_size(@carried_intro)}, fn
        {name, message}, {bodies, lines, left} ->
          body = if length(bodies) < @max_carried, do: body(message)

          line =
            "The skill #{name} was loaded too, and its text is not here: load it again if you need it."

          cond do
            body != nil and byte_size(body) + 2 <= left ->
              {:cont, {[body | bodies], lines, left - byte_size(body) - 2}}

            byte_size(line) + 2 <= left ->
              {:cont, {bodies, [line | lines], left - byte_size(line) - 2}}

            true ->
              {:halt, {bodies, lines, left}}
          end
      end)

    case Enum.reverse(bodies) ++ Enum.reverse(lines) do
      [] -> nil
      parts -> Enum.join([@carried_intro | parts], "\n\n")
    end
  end

  defp load_name(%Helyx.Message{content: [%Helyx.Message.Text{text: text} | _]} = message)
       when is_binary(text) do
    with true <- load?(message),
         [_, name] <- Regex.run(~r/\A<skill name="([a-z0-9-]{1,64})">\n/, text) do
      [name]
    else
      _ -> []
    end
  end

  defp load_name(_message), do: []

  defp load?(%Helyx.Message{role: :user}), do: true
  defp load?(%Helyx.Message{role: :tool_result, tool_name: @tool, is_error: false}), do: true
  defp load?(_message), do: false

  # Strip trailing command args after the closing `</skill>` tag when carrying a `/skill` load.
  defp body(%Helyx.Message{role: :user, content: [%Helyx.Message.Text{text: text} | _]}) do
    case :binary.matches(text, "\n</skill>") do
      [] ->
        text

      matches ->
        {at, length} = List.last(matches)
        binary_part(text, 0, at + length)
    end
  end

  defp body(%Helyx.Message{content: [%Helyx.Message.Text{text: text} | _]}), do: text

  @spec expand(String.t(), String.t() | nil, String.t()) :: String.t() | nil
  def expand(text, cwd, home \\ System.user_home!()) do
    with [_, name, args] <- Regex.run(~r/\A\s*\/([a-z0-9-]+)(\s.*|)\z/su, text),
         %Skill{} = skill <- find(scan(cwd, home), name) do
      case String.trim(args) do
        "" -> text(skill)
        args -> text(skill) <> "\n\n" <> args
      end
    else
      _ -> nil
    end
  end

  @spec find(scan(), String.t()) :: Skill.t() | nil
  def find(%{skills: skills}, name), do: Enum.find(skills, &(&1.name == name))
end
