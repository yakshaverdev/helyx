defmodule CodingAgent.WireFilesTest do
  use ExUnit.Case, async: true

  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir

  defp code(%{"ok" => false, "error" => %{"code" => code}}), do: code

  test "files.tree and files.read list, slice, and enforce path bounds", %{tmp_dir: dir} do
    # The test tmp_dir is inside this repo; the walk needs a root outside any git tree.
    root = Path.join(System.tmp_dir!(), "helyx-ops-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    files = [
      {"b.txt", "bee\n"},
      {"src/a.ex", "defmodule A, do: nil\n"},
      {"src/u.txt", "aéé"},
      {"node_modules/x.js", "x"}
    ]

    for {path, data} <- files do
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), data)
    end

    File.write!(Path.join(dir, "secret.txt"), "secret")
    File.ln_s!(Path.join(dir, "secret.txt"), Path.join(root, "link"))
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake]})
    ws = start_supervised!({WebSocket, core: core, port: 0, extensions: [CodingAgent.WireOps]})
    socket = Client.open(WebSocket.port(ws))

    tree = &Client.request(socket, "t", "files.tree", &1)
    read = &Client.request(socket, "r", "files.read", Map.merge(%{"cwd" => root}, &1))

    assert %{"ok" => true, "result" => %{"entries" => entries, "truncated" => false}} =
             tree.(%{"cwd" => root})

    assert Enum.map(entries, & &1["path"]) == ~w(b.txt link src/a.ex src/u.txt)
    assert %{"path" => "b.txt", "type" => "file", "size" => 4} = hd(entries)

    assert %{"result" => %{"entries" => [_], "truncated" => true}} =
             tree.(%{"cwd" => root, "max_entries" => 1})

    assert %{"result" => %{"entries" => [%{"path" => "src/a.ex"}, _]}} =
             tree.(%{"cwd" => root, "prefix" => "src"})

    for {label, params, expected} <- [
          {"escape prefix", %{"cwd" => root, "prefix" => "../"}, "bad_params"},
          {"relative cwd", %{"cwd" => "relative/dir"}, "invalid_cwd"},
          {"missing cwd", %{"cwd" => root <> "/missing"}, "invalid_cwd"},
          {"missing params", %{}, "bad_params"}
        ] do
      assert code(tree.(params)) == expected, label
    end

    assert %{"ok" => true, "result" => res} = read.(%{"path" => "b.txt"})
    assert {res["path"], res["content"], res["size"]} == {"b.txt", "bee\n", 4}
    assert {res["binary"], res["truncated"]} == {false, false}

    # "aéé": an offset inside the first "é" starts at the next character.
    for {label, params, content, truncated} <- [
          {"limit", %{"path" => "b.txt", "limit" => 2}, "be", true},
          {"offset", %{"path" => "b.txt", "offset" => 2}, "e\n", false},
          {"utf8 mid-char", %{"path" => "src/u.txt", "offset" => 2}, "é", false},
          {"past eof", %{"path" => "b.txt", "offset" => 99}, "", false}
        ] do
      assert %{"result" => slice} = read.(params)
      assert {slice["content"], slice["truncated"]} == {content, truncated}, label
    end

    for path <- ["../secret.txt", "src/../../x", "/etc/passwd", "link"] do
      reply = read.(%{"path" => path})
      assert code(reply) == "bad_params" and reply["error"]["text"] =~ "leaves the folder", path
    end

    for {label, params, expected} <- [
          {"missing", %{"path" => "nope.txt"}, "not_found"},
          {"directory", %{"path" => "src"}, "not_found"},
          {"bad offset", %{"path" => "b.txt", "offset" => "x"}, "bad_params"}
        ] do
      assert code(read.(params)) == expected, label
    end
  end
end
