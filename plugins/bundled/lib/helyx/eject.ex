defmodule Helyx.Eject do
  @moduledoc """
  Eject (ADR 0015 §8): the explicit opt-in that copies one bare piece into
  the product repo, so that the product owns it from then on.

  A piece is a source file of the bare layer, known by a name such as
  `"hook/approval"`. `eject/3` copies it to `<repo_root>/ejected/<name><ext>`
  and records it in `<repo_root>/.helyx/ejected.json`, so that safe mode and
  tooling know the bare layer no longer covers it.

  An eject needs the approval of a human: the `:approve` option is a
  function that gets the request and returns `:allow` or `:deny`. With no
  approver the eject is denied, so an agent cannot eject on its own.
  """

  @manifest ".helyx/ejected.json"
  @name ~r{\A[a-z0-9_]+(/[a-z0-9_]+)*\z}

  @default_pieces %{
    "hook/approval" => Helyx.Hook.Approval,
    "tool/bash" => Helyx.Tool.Bash,
    "tool/edit" => Helyx.Tool.Edit,
    "tool/read" => Helyx.Tool.Read,
    "tool/write" => Helyx.Tool.Write
  }

  @type entry :: %{
          piece: String.t(),
          ejected_at: String.t(),
          source: String.t(),
          destination: String.t(),
          sha256: String.t()
        }

  @type request :: %{
          piece: String.t(),
          repo_root: String.t(),
          source: String.t(),
          destination: String.t()
        }

  @doc """
  Ejects `piece` into the repo at `repo_root` after a human approves it.

  Options:

    * `:approve` - a function of the `t:request/0` that returns `:allow` or
      `:deny`; without it the eject is denied
    * `:pieces` - a map of piece name to source file, in place of the bare
      pieces that Helyx knows

  Returns `{:ok, entry}`, or `{:error, reason}` with a reason of
  `:invalid_name`, `:unknown_piece`, `:not_a_directory`, `:already_ejected`,
  `:destination_exists`, `:denied`, or a file error.
  """
  @spec eject(Path.t(), String.t(), keyword()) :: {:ok, entry()} | {:error, term()}
  def eject(repo_root, piece, opts \\ []) do
    root = Path.expand(repo_root)

    with :ok <- valid_name(piece),
         {:ok, source} <- source(piece, Keyword.get(opts, :pieces)),
         :ok <- regular(source),
         :ok <- directory(root),
         {:ok, entries} <- read_manifest(root),
         :ok <- not_ejected(entries, piece),
         destination = Path.join([root, "ejected", piece <> Path.extname(source)]),
         :ok <- free(destination),
         request = %{piece: piece, repo_root: root, source: source, destination: destination},
         :ok <- approve(Keyword.get(opts, :approve), request) do
      copy(root, entries, request)
    end
  end

  @doc "The pieces ejected into the repo at `repo_root`, oldest first."
  @spec list(Path.t()) :: [entry()]
  def list(repo_root) do
    case read_manifest(Path.expand(repo_root)) do
      {:ok, entries} -> entries
      {:error, reason} -> raise ArgumentError, "#{@manifest} is invalid: #{inspect(reason)}"
    end
  end

  @doc "Whether `piece` is ejected into the repo at `repo_root`."
  @spec ejected?(Path.t(), String.t()) :: boolean()
  def ejected?(repo_root, piece), do: Enum.any?(list(repo_root), &(&1.piece == piece))

  defp valid_name(piece) when is_binary(piece) do
    if Regex.match?(@name, piece), do: :ok, else: {:error, :invalid_name}
  end

  defp valid_name(_piece), do: {:error, :invalid_name}

  defp source(piece, nil) do
    case Map.fetch(@default_pieces, piece) do
      {:ok, module} -> {:ok, to_string(module.__info__(:compile)[:source])}
      :error -> {:error, :unknown_piece}
    end
  end

  defp source(piece, pieces) do
    case Map.fetch(pieces, piece) do
      {:ok, path} -> {:ok, Path.expand(path)}
      :error -> {:error, :unknown_piece}
    end
  end

  defp regular(source), do: if(File.regular?(source), do: :ok, else: {:error, :enoent})

  defp directory(root), do: if(File.dir?(root), do: :ok, else: {:error, :not_a_directory})

  defp not_ejected(entries, piece) do
    if Enum.any?(entries, &(&1.piece == piece)), do: {:error, :already_ejected}, else: :ok
  end

  defp free(destination),
    do: if(File.exists?(destination), do: {:error, :destination_exists}, else: :ok)

  defp approve(approve, request) when is_function(approve, 1) do
    case approve.(request) do
      :allow -> :ok
      _other -> {:error, :denied}
    end
  end

  defp approve(_none, _request), do: {:error, :denied}

  defp copy(root, entries, request) do
    with {:ok, content} <- File.read(request.source),
         :ok <- File.mkdir_p(Path.dirname(request.destination)),
         :ok <- File.write(request.destination, content) do
      entry = %{
        piece: request.piece,
        ejected_at: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
        source: request.source,
        destination: Path.relative_to(request.destination, root),
        sha256: :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)
      }

      case write_manifest(root, entries ++ [entry]) do
        :ok ->
          {:ok, entry}

        {:error, reason} ->
          _ = File.rm(request.destination)
          {:error, reason}
      end
    end
  end

  # The manifest is a file the agent can edit, so it is checked as input.
  defp read_manifest(root) do
    with {:ok, json} <- File.read(Path.join(root, @manifest)),
         {:ok, %{"pieces" => pieces}} when is_list(pieces) <- JSON.decode(json),
         entries when is_list(entries) <- Enum.map(pieces, &entry/1),
         false <- Enum.member?(entries, :error) do
      {:ok, entries}
    else
      {:error, :enoent} -> {:ok, []}
      {:error, reason} -> {:error, reason}
      _bad -> {:error, :invalid_manifest}
    end
  end

  @keys ["piece", "ejected_at", "source", "destination", "sha256"]

  defp entry(%{} = map) do
    if Enum.all?(@keys, &is_binary(map[&1])) do
      %{
        piece: map["piece"],
        ejected_at: map["ejected_at"],
        source: map["source"],
        destination: map["destination"],
        sha256: map["sha256"]
      }
    else
      :error
    end
  end

  defp entry(_other), do: :error

  # A write to a temporary file and a rename, so a reader never sees half a file.
  defp write_manifest(root, entries) do
    path = Path.join(root, @manifest)
    tmp = path <> ".tmp-#{System.unique_integer([:positive])}"
    json = JSON.encode!(%{"pieces" => entries})

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, json) do
      File.rename(tmp, path)
    end
  end
end
