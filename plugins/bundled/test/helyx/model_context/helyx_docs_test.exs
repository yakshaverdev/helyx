defmodule Helyx.ModelContext.HelyxDocsTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @source Path.expand("../../../lib/helyx/model_context/helyx_docs.ex", __DIR__)

  # The root is fixed when the module compiles, from the place of its file.
  # So the test compiles a copy of the source, under another name, at a place.
  defp docs_root(place) do
    name = "Helyx.ModelContext.HelyxDocsCopy#{System.unique_integer([:positive])}"
    code = String.replace(File.read!(@source), "Helyx.ModelContext.HelyxDocs", name)
    refute code == File.read!(@source)
    file = Path.join(place, "helyx_docs.ex")
    File.mkdir_p!(place)
    File.write!(file, code)
    [{module, _}] = Code.compile_file(file)

    on_exit(fn ->
      :code.purge(module)
      :code.delete(module)
    end)

    module.opts()[:docs_root]
  end

  test "a Helyx checkout is the root of its docs", %{tmp_dir: dir} do
    assert docs_root(Path.join(dir, "plugins/bundled/lib/helyx/model_context")) == dir

    assert Helyx.ModelContext.HelyxDocs.opts()[:docs_root] ==
             Path.expand("../../../../..", __DIR__)
  end

  # In a product, the same number of folders up from the Hex package is the
  # product, and its README made the product pass as the Helyx docs.
  test "a Hex package in the deps of a product has no docs root", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "README.md"), "# The product")
    refute docs_root(Path.join(dir, "deps/helyx_plugins/lib/helyx/model_context"))

    system =
      Helyx.ModelContext.Default.build(
        %Helyx.Context{},
        [
          cwd: dir,
          home: dir,
          model: %Helyx.ModelRef{provider: "fake", model: "m"},
          session_id: "s1",
          docs_root: nil
        ] ++ Keyword.delete(Helyx.ModelContext.HelyxDocs.opts(), :docs_root)
      ).system

    refute system =~ "Helyx docs"
    assert system =~ "## This session"
  end

  test "an option replaces the root", %{tmp_dir: dir} do
    assert Helyx.ModelContext.HelyxDocs.opts(docs_root: dir)[:docs_root] == dir
  end
end
