defmodule Helyx.Skills.Frontmatter do
  @moduledoc false
  # Reads `name` and `description` strings from `SKILL.md` YAML frontmatter.

  @frontmatter ~r/\A---[ \t]*\r?\n((?:.*?\r?\n)?)---[ \t]*(?:\r?\n|\z)/s
  # Reject YAML anchors, aliases, and explicit tags before parsing.
  @unsafe_yaml ~r/(?:^|[\s\[:,\{])(?:&[A-Za-z0-9_-]|\*[A-Za-z0-9_-]|!)/m

  @spec read(String.t(), keyword()) :: {:ok, %{String.t() => String.t()}} | {:error, String.t()}
  def read(content, opts \\ []) do
    with {:ok, map} <- read_map(content, opts), do: extract(map)
  end

  @doc false
  @spec read_map(String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def read_map(content, opts \\ []) do
    case Regex.run(@frontmatter, strip_bom(content)) do
      [_, yaml] -> parse(yaml, Keyword.get(opts, :max_bytes))
      nil -> {:error, "no frontmatter between two --- lines"}
    end
  end

  defp strip_bom(<<0xFEFF::utf8, rest::binary>>), do: rest
  defp strip_bom(content), do: content

  defp parse(yaml, max_bytes) do
    cond do
      Regex.match?(@unsafe_yaml, yaml) ->
        {:error, "frontmatter cannot use YAML anchors, aliases, or tags"}

      is_integer(max_bytes) and byte_size(yaml) > max_bytes ->
        {:error, "frontmatter exceeds #{max_bytes} bytes"}

      true ->
        case YamlElixir.read_from_string(yaml) do
          {:ok, %{} = map} -> {:ok, map}
          {:ok, _other} -> {:error, "the frontmatter must be a YAML mapping"}
          {:error, error} -> {:error, Exception.message(error)}
        end
    end
  end

  defp extract(%{"name" => name, "description" => description})
       when is_binary(name) and name != "" and is_binary(description) and description != "" do
    {:ok, %{"name" => name, "description" => description}}
  end

  defp extract(%{} = map) do
    if non_empty?(map["name"]),
      do: {:error, "the frontmatter has no description string"},
      else: {:error, "the frontmatter has no name string"}
  end

  defp non_empty?(value), do: is_binary(value) and value != ""
end
