defmodule Helyx.Voice.ModelCache do
  @moduledoc """
  The local cache of speech model files (GGUF, ONNX), by default in
  `~/.helyx/speech/models/`.

  A model file counts only when it is verified: a `<file>.verified` sidecar
  holds `sha256:size:mtime_ms:inode:dev` of the file, and the size, mtime,
  inode, and device still match the file. `verify/2` hashes a file and
  writes its sidecar; `find/2` gives the path of a verified file without a
  hash. The mtime compares in whole seconds, so sidecars that another tool
  wrote with millisecond mtimes match too.

  Options of `find/2`:

    * `:dir` - the cache directory (default `~/.helyx/speech/models`).
    * `:fallback_dirs` - more directories to read, in order, after `:dir`,
      such as `~/.t3/userdata/speech/models` (default `[]`). Helyx writes
      no file there.
    * `:sha256` - the hash that the sidecar must hold, in lowercase hex.
  """

  @chunk_bytes 2 * 1024 * 1024

  @doc "The default cache directory."
  @spec default_dir() :: Path.t()
  def default_dir, do: Path.expand("~/.helyx/speech/models")

  @doc """
  Gives the path of the verified model file `name` in the first directory
  that has one. `name` is a bare file name.

  Errors: `{:invalid_name, name}`, `:not_found` (no directory has the
  file), and `:unverified` (a file is there, with no sidecar that matches).
  """
  @spec find(String.t(), keyword()) ::
          {:ok, Path.t()} | {:error, :not_found | :unverified | {:invalid_name, term()}}
  def find(name, opts \\ []) do
    if name?(name) do
      dirs = [Keyword.get(opts, :dir, default_dir()) | Keyword.get(opts, :fallback_dirs, [])]
      paths = for dir <- dirs, path = Path.join(dir, name), File.regular?(path), do: path

      case Enum.find(paths, &verified?(&1, opts[:sha256])) do
        nil when paths == [] -> {:error, :not_found}
        nil -> {:error, :unverified}
        path -> {:ok, path}
      end
    else
      {:error, {:invalid_name, name}}
    end
  end

  @doc """
  Hashes the file at `path`, checks the hash against `sha256` (lowercase
  hex), and writes the sidecar `<path>.verified`.

  Errors: `{:checksum_mismatch, actual}` and the POSIX error of a read or a
  write.
  """
  @spec verify(Path.t(), String.t()) :: :ok | {:error, term()}
  def verify(path, sha256) do
    with {:ok, stat} <- File.stat(path, time: :posix),
         {:ok, actual} <- hash(path) do
      if actual == String.downcase(sha256),
        do: File.write(marker(path), Enum.join([actual | stamp(stat)], ":")),
        else: {:error, {:checksum_mismatch, actual}}
    end
  end

  defp name?(name),
    do: is_binary(name) and name not in ["", ".", ".."] and Path.basename(name) == name

  defp verified?(path, expected) do
    with {:ok, stat} <- File.stat(path, time: :posix),
         {:ok, text} <- File.read(marker(path)),
         [sha, size, mtime_ms, inode, dev] <- String.split(String.trim(text), ":"),
         true <- expected == nil or sha == String.downcase(expected),
         {mtime_ms, ""} <- Integer.parse(mtime_ms) do
      [size, div(mtime_ms, 1000), inode, dev] ==
        [to_string(stat.size), stat.mtime, to_string(stat.inode), to_string(stat.major_device)]
    else
      _ -> false
    end
  end

  defp stamp(stat),
    do: Enum.map([stat.size, stat.mtime * 1000, stat.inode, stat.major_device], &to_string/1)

  defp marker(path), do: path <> ".verified"

  defp hash(path) do
    hash =
      path
      |> File.stream!(@chunk_bytes)
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()

    {:ok, Base.encode16(hash, case: :lower)}
  rescue
    error in File.Error -> {:error, error.reason}
  end
end
