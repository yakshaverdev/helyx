defmodule Helyx.ModelContext.HelyxDocsTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @source Path.expand("../../../lib/helyx/model_context/helyx_docs.ex", __DIR__)

  # The root is fixed when the module compiles, from the place of its file.
  # So the test compiles a copy of the source, under another name, at a place.
  defp compile_copy(place) do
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

    module
  end

  test "a Helyx checkout is the root of its docs", %{tmp_dir: dir} do
    copy = compile_copy(Path.join(dir, "plugins/bundled/lib/helyx/model_context"))
    assert copy.opts()[:docs_root] == dir

    assert Helyx.ModelContext.HelyxDocs.opts()[:docs_root] ==
             Path.expand("../../../../..", __DIR__)

    root = Helyx.ModelContext.HelyxDocs.opts()[:docs_root]

    for {_topic, paths} <- Helyx.ModelContext.HelyxDocs.opts()[:docs_map],
        rel <- paths do
      assert File.regular?(Path.join(root, rel)),
             "missing doc file referenced in HelyxDocs: #{rel}"
    end
  end

  # In a product, the same number of folders up from the Hex package is the
  # product, and its README made the product pass as the Helyx docs.
  test "a Hex package in the deps of a product has no docs root", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "README.md"), "# The product")
    copy = compile_copy(Path.join(dir, "deps/helyx_plugins/lib/helyx/model_context"))
    opts = copy.opts()
    refute opts[:docs_root]

    system =
      Helyx.ModelContext.Default.build(
        %Helyx.Context{},
        [
          cwd: dir,
          home: dir,
          model: %Helyx.ModelRef{provider: "fake", model: "m"},
          session_id: "s1"
        ] ++ opts
      )
      |> Helyx.Context.system_text()

    refute system =~ "Helyx docs"
    assert system =~ "## This session"
  end

  test "an option replaces the root", %{tmp_dir: dir} do
    assert Helyx.ModelContext.HelyxDocs.opts(docs_root: dir)[:docs_root] == dir
  end
end
