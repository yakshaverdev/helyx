defmodule Helyx.Skills.Frontmatter do
  @moduledoc false
  # Reads `name` and `description` strings from `SKILL.md` YAML frontmatter.

  @frontmatter ~r/\A---[ \t]*\r?\n((?:.*?\r?\n)?)---[ \t]*(?:\r?\n|\z)/s
  # Reject YAML anchors, aliases, and explicit tags before parsing.
  @unsafe_yaml ~r/(?:^|[\s\[:,\{])(?:&[A-Za-z0-9_-]|\*[A-Za-z0-9_-]|!)/m

  @spec read(String.t()) :: {:ok, %{String.t() => String.t()}} | {:error, String.t()}
  def read(content) do
    case Regex.run(@frontmatter, strip_bom(content)) do
      [_, yaml] -> parse(yaml)
      nil -> {:error, "no frontmatter between two --- lines"}
    end
  end

  defp strip_bom(<<0xFEFF::utf8, rest::binary>>), do: rest
  defp strip_bom(content), do: content

  defp parse(yaml) do
    if Regex.match?(@unsafe_yaml, yaml) do
      {:error, "frontmatter cannot use YAML anchors, aliases, or tags"}
    else
      yaml |> YamlElixir.read_from_string() |> extract()
    end
  end

  defp extract({:ok, %{"name" => name, "description" => description}})
       when is_binary(name) and name != "" and is_binary(description) and description != "" do
    {:ok, %{"name" => name, "description" => description}}
  end

  defp extract({:ok, %{} = map}) do
    if non_empty?(map["name"]),
      do: {:error, "the frontmatter has no description string"},
      else: {:error, "the frontmatter has no name string"}
  end

  defp extract({:ok, _other}), do: {:error, "the frontmatter must be a YAML mapping"}
  defp extract({:error, error}), do: {:error, Exception.message(error)}

  defp non_empty?(value), do: is_binary(value) and value != ""
end
