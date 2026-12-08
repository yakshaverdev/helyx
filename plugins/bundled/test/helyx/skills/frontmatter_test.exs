defmodule Helyx.Skills.FrontmatterTest do
  use ExUnit.Case, async: true

  alias Helyx.Skills.Frontmatter

  defp read(yaml), do: Frontmatter.read("---\n" <> yaml <> "---\nBody.\n")

  test "reads plain, quoted, and block-scalar name and description" do
    assert {:ok, %{"name" => "pdf-processing", "description" => desc}} =
             read("""
             name: pdf-processing
             description: Extract PDF text, fill forms, merge files.
             license: Apache-2.0
             metadata:
               author: example-org
             """)

    assert desc == "Extract PDF text, fill forms, merge files."

    assert {:ok, %{"name" => "x", "description" => "Line one\nLine two\n"}} =
             read("name: x\ndescription: |\n  Line one\n  Line two\n")

    assert {:ok, %{"name" => "x", "description" => "It's # quoted"}} =
             read("name: x\ndescription: 'It''s # quoted' # comment\n")
  end

  test "handles UTF-8 BOM and CRLF" do
    content = <<0xFEFF::utf8>> <> "---\r\nname: bom\r\ndescription: ok\r\n---\r\nBody\r\n"
    assert {:ok, %{"name" => "bom", "description" => "ok"}} = Frontmatter.read(content)
  end

  test "rejects missing frontmatter, non-string values, and invalid YAML" do
    assert {:error, "no frontmatter between two --- lines"} = Frontmatter.read("Just text\n")
    assert {:error, _} = read("name: 123\ndescription: ok\n")
    assert {:error, _} = read("name: x\ndescription: [a, b]\n")
    assert {:error, _} = read("name: x\n")
    assert {:error, _} = read("name: \"unclosed\ndescription: ok\n")
  end
end
