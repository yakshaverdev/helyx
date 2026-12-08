defmodule Helyx.Hub.Store.SQLite.Disk do
  @moduledoc false
  # Simple file checks and 0600 permissions for the SQLite store file and its sidecars.

  @sidecars ["-wal", "-shm", "-journal"]

  @spec check(Path.t()) :: :ok | :missing | {:error, {:invalid_option, :path}}
  def check(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> :ok
      {:error, :enoent} -> :missing
      _ -> {:error, {:invalid_option, :path}}
    end
  end

  @spec create(Path.t()) :: :ok | {:error, {:invalid_option, :path}}
  def create(path) do
    with :ok <- File.touch(path),
         :ok <- File.chmod(path, 0o600) do
      :ok
    else
      _ -> {:error, {:invalid_option, :path}}
    end
  end

  @spec own(Path.t()) :: :ok | {:error, {:invalid_option, :path}}
  def own(path) do
    Enum.reduce_while(["" | @sidecars], :ok, fn suffix, :ok ->
      case File.chmod(path <> suffix, 0o600) do
        :ok -> {:cont, :ok}
        {:error, :enoent} -> {:cont, :ok}
        {:error, _} -> {:halt, {:error, {:invalid_option, :path}}}
      end
    end)
  end
end
