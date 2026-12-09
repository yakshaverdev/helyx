defmodule Helyx.ProjectConfig do
  @moduledoc """
  The project config of a repository, `<root>/.helyx/project.json`: a list
  of named shell scripts with lifecycle flags. A script with
  `runOnWorktreeCreate` runs in a new worktree in place of
  `.helyx/worktree-setup` (`Helyx.Worktree.create/4`), and a script with
  `runOnSettle` runs at `run_settle_hooks/2`. See
  `docs/features/worktree-sessions.md`.
  """

  defmodule Script do
    @moduledoc "One script of `.helyx/project.json`."

    @enforce_keys [:id, :name, :command]
    defstruct [
      :id,
      :name,
      :command,
      run_on_worktree_create: false,
      run_on_settle: false,
      stop_on_settle: false,
      preview_url: nil
    ]

    @type t :: %__MODULE__{
            id: String.t(),
            name: String.t(),
            command: String.t(),
            run_on_worktree_create: boolean(),
            run_on_settle: boolean(),
            stop_on_settle: boolean(),
            preview_url: String.t() | nil
          }
  end

  defstruct scripts: []

  @type t :: %__MODULE__{scripts: [Script.t()]}

  @max_bytes 65_536
  @max_scripts 50
  @settle_ms 120_000

  @flags [
    {"runOnWorktreeCreate", :run_on_worktree_create},
    {"runOnSettle", :run_on_settle},
    {"stopOnSettle", :stop_on_settle}
  ]

  @doc false
  def max_bytes, do: @max_bytes

  @doc false
  def max_scripts, do: @max_scripts

  @doc false
  def settle_ms, do: @settle_ms

  @doc """
  Reads and checks `<root>/.helyx/project.json`. A missing file gives no
  scripts. A file over `max_bytes/0`, not valid UTF-8 JSON, with over
  `max_scripts/0` scripts, or with a script of the wrong shape gives an
  error that names the file. Keys that the schema does not name are left out.
  """
  @spec load(Path.t()) :: {:ok, t()} | {:error, String.t()}
  def load(root) do
    file = Path.join([root, ".helyx", "project.json"])

    with {:ok, text} <- read(file),
         {:ok, value} <- decode(text),
         {:ok, scripts} <- scripts(value) do
      {:ok, %__MODULE__{scripts: scripts}}
    else
      :absent -> {:ok, %__MODULE__{}}
      {:error, reason} -> {:error, "#{file}: #{reason}"}
    end
  end

  @doc """
  Runs, in order in the worktree at `path`, each script of its project
  config with `runOnSettle`, with `bash -c` and no tool hands (`hold: false`,
  ADR 0004). All the scripts share one deadline, `settle_ms/0`; the option
  `:settle_ms` replaces it, for tests only. The first failure stops the run.
  The result is the output tail of the scripts, `nil` when none ran.
  """
  @spec run_settle_hooks(Path.t(), keyword()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def run_settle_hooks(path, opts \\ []) do
    path = Path.expand(path)
    limit = Keyword.get(opts, :settle_ms, settle_ms())

    with {:ok, config} <- load(path) do
      config.scripts
      |> Enum.filter(& &1.run_on_settle)
      |> Helyx.Worktree.run_scripts(path, limit, hold: false)
    end
  end

  defp read(file) do
    case File.open(file, [:read, :binary], &IO.binread(&1, @max_bytes + 1)) do
      {:ok, data} when is_binary(data) and byte_size(data) > @max_bytes ->
        {:error, "the file is over #{@max_bytes} bytes"}

      {:ok, data} when is_binary(data) ->
        {:ok, data}

      {:ok, :eof} ->
        {:ok, ""}

      {:error, :enoent} ->
        :absent

      {:error, reason} ->
        {:error, "the file was not read: #{:file.format_error(reason)}"}
    end
  end

  defp decode(text) do
    with true <- String.valid?(text),
         {:ok, value} <- Helyx.JSON.decode(text) do
      {:ok, value}
    else
      _invalid -> {:error, "the file is not valid UTF-8 JSON"}
    end
  end

  defp scripts(%{"scripts" => list}) when is_list(list) and length(list) > @max_scripts,
    do: {:error, "the file has over #{@max_scripts} scripts"}

  defp scripts(%{"scripts" => list}) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {item, index}, {:ok, acc} ->
      case script(item) do
        {:ok, script} -> {:cont, {:ok, [script | acc]}}
        {:error, reason} -> {:halt, {:error, "script #{index}: #{reason}"}}
      end
    end)
    |> case do
      {:ok, scripts} -> {:ok, Enum.reverse(scripts)}
      error -> error
    end
  end

  defp scripts(%{"scripts" => _other}), do: {:error, "\"scripts\" must be a list"}
  defp scripts(%{}), do: {:ok, []}
  defp scripts(_other), do: {:error, "the file must hold a JSON object"}

  defp script(%{"id" => id, "name" => name, "command" => command} = item)
       when is_binary(id) and is_binary(name) and is_binary(command) do
    with {:ok, script} <- flags(item, %Script{id: id, name: name, command: command}) do
      case Map.get(item, "previewUrl") do
        nil -> {:ok, script}
        url when is_binary(url) -> {:ok, %{script | preview_url: url}}
        _other -> {:error, "\"previewUrl\" must be a string"}
      end
    end
  end

  defp script(_item),
    do: {:error, "a script must be an object with the strings \"id\", \"name\", and \"command\""}

  defp flags(item, script) do
    Enum.reduce_while(@flags, {:ok, script}, fn {key, field}, {:ok, script} ->
      case Map.get(item, key) do
        nil -> {:cont, {:ok, script}}
        flag when is_boolean(flag) -> {:cont, {:ok, Map.put(script, field, flag)}}
        _other -> {:halt, {:error, "\"#{key}\" must be a boolean"}}
      end
    end)
  end
end
