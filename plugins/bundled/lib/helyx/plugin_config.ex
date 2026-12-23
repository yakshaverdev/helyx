defmodule Helyx.PluginConfig do
  @moduledoc false
  # Resolves bundled plugin configuration from per-Core `plugin_config` first,
  # falling back to `:helyx_plugins` application env when unset or when no Core
  # is active (e.g. direct unit-test calls).

  @spec current_core() :: Helyx.Core.name() | nil
  def current_core do
    Helyx.Tool.context().core
  rescue
    ArgumentError -> nil
  end

  @spec fetch(Helyx.Core.name() | nil, atom()) :: {:ok, term()} | :error
  def fetch(nil, key) when is_atom(key), do: Application.fetch_env(:helyx_plugins, key)

  def fetch(core, key) when is_atom(core) and is_atom(key) do
    case Helyx.Core.fetch_plugin_config(core, key) do
      {:ok, _value} = hit -> hit
      :error -> Application.fetch_env(:helyx_plugins, key)
    end
  end

  @spec get(Helyx.Core.name() | nil, atom(), term()) :: term()
  def get(core, key, default \\ nil) do
    case fetch(core, key) do
      {:ok, value} -> value
      :error -> default
    end
  end

  @spec from_map(%{atom() => term()}, atom(), term()) :: term()
  def from_map(config, key, default \\ nil) when is_map(config) and is_atom(key) do
    case Map.fetch(config, key) do
      {:ok, value} -> value
      :error -> Application.get_env(:helyx_plugins, key, default)
    end
  end
end
