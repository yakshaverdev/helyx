defmodule Helyx.EjectTest do
  # Eject (ADR 0015 §8): a human approves the copy of one bare piece into
  # the product repo, and the repo records it in .helyx/ejected.json.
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
    refute File.exists?(Path.join(repo, "ejected"))
  end

  test "an approver that denies, or answers anything but :allow, denies it", ctx do
    for answer <- [:deny, :yes, true] do
      assert Eject.eject(ctx.repo, "shell/main", pieces: ctx.pieces, approve: fn _ -> answer end) ==
               {:error, :denied}
    end

    refute Eject.ejected?(ctx.repo, "shell/main")
  end

  test "an approved eject copies the piece and records it", ctx do
    assert {:ok, entry} =
             Eject.eject(ctx.repo, "shell/main", pieces: ctx.pieces, approve: &allow/1)

    destination = Path.join(ctx.repo, "ejected/shell/main.ex")
    assert_received {:asked, %{piece: "shell/main", source: source, destination: ^destination}}
    assert source == ctx.source

    assert File.read!(destination) == File.read!(ctx.source)
    sha = :crypto.hash(:sha256, File.read!(ctx.source)) |> Base.encode16(case: :lower)

    assert %{
             piece: "shell/main",
             source: ^source,
             destination: "ejected/shell/main.ex",
             sha256: ^sha,
             ejected_at: at
           } = entry

    assert {:ok, _, 0} = DateTime.from_iso8601(at)

    assert Eject.list(ctx.repo) == [entry]
    assert Eject.ejected?(ctx.repo, "shell/main")
    refute Eject.ejected?(ctx.repo, "other")

    manifest = ctx.repo |> Path.join(".helyx/ejected.json") |> File.read!() |> JSON.decode!()
    assert [%{"piece" => "shell/main", "sha256" => ^sha}] = manifest["pieces"]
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

  test "an unknown piece is refused", %{repo: repo} do
    assert Eject.eject(repo, "no/such", approve: &allow/1) == {:error, :unknown_piece}

    assert Eject.eject(repo, "no/such", pieces: %{}, approve: &allow/1) ==
             {:error, :unknown_piece}
  end

  test "a file already at the destination is not overwritten", ctx do
    destination = Path.join(ctx.repo, "ejected/shell/main.ex")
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

  test "a bare piece that Helyx knows ejects from its source", %{repo: repo} do
    assert {:ok, entry} = Eject.eject(repo, "hook/approval", approve: &allow/1)
    assert entry.destination == "ejected/hook/approval.ex"
    assert File.read!(Path.join(repo, entry.destination)) =~ "defmodule Helyx.Hook.Approval"
  end
end
