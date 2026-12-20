defmodule Helyx.EjectTest do
  # Eject (ADR 0015 §8): a human approves the copy of one bare piece into
  # the product's compiled source tree with a distinct product module name,
  # and the repo records provenance in .helyx/ejected.json.
  use ExUnit.Case, async: true

  alias Helyx.Eject

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    source = Path.join(dir, "bare/shell.ex")
    File.mkdir_p!(Path.dirname(source))
    File.write!(source, "defmodule Shell do end\n")
    %{repo: repo, source: source, pieces: %{"shell/main" => source}}
  end

  defp allow(request) do
    send(self(), {:asked, request})
    :allow
  end

  test "with no approver the eject is denied", %{repo: repo, pieces: pieces} do
    assert Eject.eject(repo, "shell/main", pieces: pieces) == {:error, :denied}
    assert Eject.list(repo) == []
    refute File.exists?(Path.join(repo, "lib"))
  end

  test "an approver that denies, or answers anything but :allow, denies it", ctx do
    for answer <- [:deny, :yes, true] do
      assert Eject.eject(ctx.repo, "shell/main", pieces: ctx.pieces, approve: fn _ -> answer end) ==
               {:error, :denied}
    end

    refute Eject.ejected?(ctx.repo, "shell/main")
  end

  test "an approved eject writes into lib/ with a distinct module name and records provenance",
       ctx do
    assert {:ok, entry} =
             Eject.eject(ctx.repo, "shell/main", pieces: ctx.pieces, approve: &allow/1)

    destination = Path.join(ctx.repo, "lib/ejected/shell/main.ex")

    assert_received {:asked,
                     %{
                       piece: "shell/main",
                       source: source,
                       destination: ^destination,
                       module: "Ejected.Shell.Main",
                       original_module: "Shell"
                     }}

    assert source == ctx.source

    written = File.read!(destination)
    assert written == "defmodule Ejected.Shell.Main do end\n"
    sha = :crypto.hash(:sha256, written) |> Base.encode16(case: :lower)

    assert %{
             piece: "shell/main",
             source: ^source,
             destination: "lib/ejected/shell/main.ex",
             module: "Ejected.Shell.Main",
             original_module: "Shell",
             sha256: ^sha,
             ejected_at: at
           } = entry

    assert {:ok, _, 0} = DateTime.from_iso8601(at)

    assert Eject.list(ctx.repo) == [entry]
    assert Eject.ejected?(ctx.repo, "shell/main")
    refute Eject.ejected?(ctx.repo, "other")

    manifest = ctx.repo |> Path.join(".helyx/ejected.json") |> File.read!() |> JSON.decode!()

    assert [
             %{
               "piece" => "shell/main",
               "sha256" => ^sha,
               "module" => "Ejected.Shell.Main",
               "original_module" => "Shell"
             }
           ] = manifest["pieces"]

    assert Path.wildcard(Path.join(ctx.repo, ".helyx/*.tmp-*")) == []
  end

  test "a second eject of the same piece is refused", ctx do
    opts = [pieces: ctx.pieces, approve: &allow/1]
    assert {:ok, _} = Eject.eject(ctx.repo, "shell/main", opts)
    assert Eject.eject(ctx.repo, "shell/main", opts) == {:error, :already_ejected}
    assert length(Eject.list(ctx.repo)) == 1
  end

  test "names with traversal or odd characters are refused before the approver", ctx do
    pieces = Map.merge(ctx.pieces, %{"../escape" => ctx.source, "/abs" => ctx.source})

    for name <- ["../escape", "/abs", "a/../b", "a//b", "A", "", "a/", nil] do
      assert Eject.eject(ctx.repo, name, pieces: pieces, approve: &allow/1) ==
               {:error, :invalid_name}
    end

    refute_received {:asked, _}
  end

  test "refuses redefining a Helyx framework module name", ctx do
    for mod <- [Helyx.Hook.Approval, "Helyx.Tool.Read", "Helyx", "bad_mod"] do
      assert Eject.eject(ctx.repo, "shell/main",
               pieces: ctx.pieces,
               module: mod,
               approve: &allow/1
             ) == {:error, :invalid_module}
    end

    refute_received {:asked, _}
  end

  test "an unknown piece is refused", %{repo: repo} do
    assert Eject.eject(repo, "no/such", approve: &allow/1) == {:error, :unknown_piece}

    assert Eject.eject(repo, "no/such", pieces: %{}, approve: &allow/1) ==
             {:error, :unknown_piece}
  end

  test "a file already at the destination is not overwritten", ctx do
    destination = Path.join(ctx.repo, "lib/ejected/shell/main.ex")
    File.mkdir_p!(Path.dirname(destination))
    File.write!(destination, "mine")

    assert Eject.eject(ctx.repo, "shell/main", pieces: ctx.pieces, approve: &allow/1) ==
             {:error, :destination_exists}

    assert File.read!(destination) == "mine"
  end

  test "a repo root that is not a folder is refused", ctx do
    assert Eject.eject(Path.join(ctx.repo, "none"), "shell/main",
             pieces: ctx.pieces,
             approve: &allow/1
           ) == {:error, :not_a_directory}
  end

  test "a broken manifest is an error, not an empty list", ctx do
    File.mkdir_p!(Path.join(ctx.repo, ".helyx"))
    File.write!(Path.join(ctx.repo, ".helyx/ejected.json"), ~s({"pieces": [{"piece": 1}]}))

    assert Eject.eject(ctx.repo, "shell/main", pieces: ctx.pieces, approve: &allow/1) ==
             {:error, :invalid_manifest}

    assert_raise ArgumentError, fn -> Eject.list(ctx.repo) end
  end

  test "existing legacy manifests without module fields remain readable", ctx do
    File.mkdir_p!(Path.join(ctx.repo, ".helyx"))

    legacy = %{
      "pieces" => [
        %{
          "piece" => "hook/approval",
          "ejected_at" => "2026-01-01T00:00:00Z",
          "source" => "/old/approval.ex",
          "destination" => "ejected/hook/approval.ex",
          "sha256" => "deadbeef"
        }
      ]
    }

    File.write!(Path.join(ctx.repo, ".helyx/ejected.json"), JSON.encode!(legacy))

    assert [%{piece: "hook/approval", destination: "ejected/hook/approval.ex"}] =
             Eject.list(ctx.repo)

    assert Eject.ejected?(ctx.repo, "hook/approval")
  end

  test "source_root resolves known pieces without falling back to build-machine metadata",
       %{tmp_dir: dir, repo: repo} do
    empty_sources = Path.join(dir, "empty_sources")
    File.mkdir_p!(empty_sources)

    assert Eject.eject(repo, "hook/approval", source_root: empty_sources, approve: &allow/1) ==
             {:error, :source_not_found}

    # Packaged flat source layout under source_root.
    packaged = Path.join(dir, "packaged")
    src = Path.join(packaged, "hook/approval.ex")
    File.mkdir_p!(Path.dirname(src))
    File.write!(src, "defmodule Helyx.Hook.Approval do\n  def marker, do: :packaged\nend\n")

    assert {:ok, entry} =
             Eject.eject(repo, "hook/approval",
               app: "crm",
               source_root: packaged,
               approve: &allow/1
             )

    assert entry.source == src
    assert entry.destination == "lib/crm/ejected/hook/approval.ex"
    assert entry.module == "Crm.Ejected.Hook.Approval"
    assert entry.original_module == "Helyx.Hook.Approval"

    content = File.read!(Path.join(repo, entry.destination))
    assert content =~ "defmodule Crm.Ejected.Hook.Approval do"
    assert content =~ "def marker, do: :packaged"
    refute content =~ "defmodule Helyx.Hook.Approval"
  end

  test "ejected piece compiles cleanly as a distinct product module and can be selected in Core",
       %{tmp_dir: dir} do
    name = "eject_app_#{System.unique_integer([:positive])}"
    product_dir = Path.join(dir, name)
    assert {:ok, _} = Helyx.Product.Scaffold.generate(product_dir, name: name)

    bundled_root = Path.expand("../..", __DIR__)

    assert {:ok, entry} =
             Eject.eject(product_dir, "tool/read",
               source_root: bundled_root,
               approve: &allow/1
             )

    expected_mod = "#{Macro.camelize(name)}.Ejected.Tool.Read"
    assert entry.destination == "lib/#{name}/ejected/tool/read.ex"
    assert entry.module == expected_mod
    assert entry.original_module == "Helyx.Tool.Read"

    full_path = Path.join(product_dir, entry.destination)
    [{compiled_mod, _bin}] = Code.compile_file(full_path)

    on_exit(fn ->
      :code.purge(compiled_mod)
      :code.delete(compiled_mod)
    end)

    assert compiled_mod == Module.concat([expected_mod])
    assert compiled_mod != Helyx.Tool.Read
    assert compiled_mod.name() == "read"

    # Product selects the ejected module in place of Helyx.Tool.Read.
    selected = Eject.select(product_dir, [Helyx.Provider.Fake, Helyx.Tool.Read])
    assert selected == [Helyx.Provider.Fake, compiled_mod]

    core = :"eject_core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: selected})
    assert Helyx.Core.plugins(core, Helyx.Tool) == [compiled_mod]

    # Verify the ejected module actually works in place of the framework module.
    sample = Path.join(product_dir, "sample.txt")
    File.write!(sample, "hello ejected\n")
    assert {:ok, output} = compiled_mod.run(%{"path" => "sample.txt"}, product_dir)
    assert output =~ "hello ejected"
  end

  test "rejects absolute Elixir.Helyx.* aliases and single-segment module names", %{tmp_dir: dir} do
    src = Path.join(dir, "sample.ex")
    File.write!(src, "defmodule Helyx.Tool.Sample do\n  def ok, do: :ok\nend\n")
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)

    for bad <- ["Elixir.Helyx.Tool.Read", "Elixir.Elixir.Helyx.Tool.Read", "String", "Elixir"] do
      assert {:error, :invalid_module} =
               Eject.eject(repo, "tool/sample",
                 pieces: %{"tool/sample" => src},
                 module: bad,
                 approve: fn _ -> :allow end
               )
    end
  end

  test "rewrites internal references to secondary modules defined in the same source file", %{
    tmp_dir: dir
  } do
    src = Path.join(dir, "multi.ex")

    File.write!(src, """
    defmodule Helyx.Tool.Multi.Helper do
      def greet, do: "from ejected helper"
    end

    defmodule Helyx.Tool.Multi do
      alias Helyx.Tool.Multi.Helper
      def run, do: Helper.greet() <> " / " <> Helyx.Tool.Multi.Helper.greet()
    end
    """)

    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    suffix = System.unique_integer([:positive])
    target = "Acme#{suffix}.Ejected.Tool.Multi"

    assert {:ok, entry} =
             Eject.eject(repo, "tool/multi",
               pieces: %{"tool/multi" => src},
               module: target,
               approve: fn _ -> :allow end
             )

    content = File.read!(Path.join(repo, entry.destination))
    refute content =~ "Helyx.Tool.Multi"
    assert content =~ "defmodule #{target}.Helper do"
    assert content =~ "alias #{target}.Helper"
    assert content =~ "#{target}.Helper.greet()"

    compiled = Code.compile_file(Path.join(repo, entry.destination))
    mods = Enum.map(compiled, &elem(&1, 0))

    on_exit(fn ->
      for m <- mods do
        :code.purge(m)
        :code.delete(m)
      end
    end)

    main_mod = String.to_existing_atom("Elixir." <> target)
    assert main_mod.run() == "from ejected helper / from ejected helper"
  end

  test "select/2 returns plugins unchanged instead of crashing on a malformed manifest", %{
    tmp_dir: dir
  } do
    File.mkdir_p!(Path.join(dir, ".helyx"))
    File.write!(Path.join(dir, ".helyx/ejected.json"), "{broken json")
    plugins = [Helyx.Provider.Fake, Helyx.Tool.Read]

    ExUnit.CaptureLog.capture_log(fn ->
      assert Eject.select(dir, plugins) == plugins
    end)
  end

  test "does not rewrite references to external child modules defined in other files", %{
    tmp_dir: dir
  } do
    src = Path.join(dir, "web.ex")

    File.write!(src, """
    defmodule Helyx.Tool.Web do
      alias Helyx.Tool.Web.Text
      def run, do: Text.clean("ok")
    end
    """)

    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)

    assert {:ok, entry} =
             Eject.eject(repo, "tool/web",
               pieces: %{"tool/web" => src},
               module: "Acme.Ejected.Tool.Web",
               approve: fn _ -> :allow end
             )

    content = File.read!(Path.join(repo, entry.destination))
    assert content =~ "defmodule Acme.Ejected.Tool.Web do"
    assert content =~ "alias Helyx.Tool.Web.Text"
  end
end
