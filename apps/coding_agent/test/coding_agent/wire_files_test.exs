defmodule CodingAgent.WireFilesTest do
  use ExUnit.Case, async: true
  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket
  @moduletag :tmp_dir

  defp code(%{"ok" => false, "error" => %{"code" => code}}), do: code

  describe "files.tree and files.read" do
    # The tmp dir of a test is inside this repository: the walk needs a root outside any.
    setup %{tmp_dir: dir} do
      root = Path.join(System.tmp_dir!(), "helyx-ops-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(root) end)

      for {path, data} <- [
            {"b.txt", "bee\n"},
            {"src/a.ex", "defmodule A, do: nil\n"},
            {"src/u.txt", "aéé"},
            {"node_modules/x.js", "x"}
          ] do
        File.mkdir_p!(Path.dirname(Path.join(root, path)))
        File.write!(Path.join(root, path), data)
      end

      File.write!(Path.join(dir, "secret.txt"), "secret")
      File.ln_s!(Path.join(dir, "secret.txt"), Path.join(root, "link"))
      core = :"core_#{System.unique_integer([:positive])}"
      start_supervised!({Helyx.Core, name: core, plugins: [Fake]})
      ws = start_supervised!({WebSocket, core: core, port: 0, extensions: [CodingAgent.WireOps]})
      %{root: root, socket: Client.open(WebSocket.port(ws))}
    end

    test "files.tree lists the files under the folder", %{root: root, socket: socket} do
      assert %{"ok" => true, "result" => %{"entries" => entries, "truncated" => false}} =
               Client.request(socket, "1", "files.tree", %{"cwd" => root})

      assert Enum.map(entries, & &1["path"]) == ~w(b.txt link src/a.ex src/u.txt)
      assert %{"path" => "b.txt", "type" => "file", "size" => 4} = hd(entries)

      assert %{"result" => %{"entries" => [_], "truncated" => true}} =
               Client.request(socket, "2", "files.tree", %{"cwd" => root, "max_entries" => 1})

      assert %{"result" => %{"entries" => [%{"path" => "src/a.ex"}, _]}} =
               Client.request(socket, "3", "files.tree", %{"cwd" => root, "prefix" => "src"})

      assert code(Client.request(socket, "4", "files.tree", %{"cwd" => root, "prefix" => "../"})) ==
               "bad_params"

      assert code(Client.request(socket, "5", "files.tree", %{"cwd" => "relative/dir"})) ==
               "invalid_cwd"

      assert code(Client.request(socket, "6", "files.tree", %{"cwd" => root <> "/missing"})) ==
               "invalid_cwd"

      assert code(Client.request(socket, "7", "files.tree", %{})) == "bad_params"
    end

    test "files.read reads a file, with an offset and a limit", %{root: root, socket: socket} do
      assert %{
               "ok" => true,
               "result" => %{
                 "path" => "b.txt",
                 "content" => "bee\n",
                 "binary" => false,
                 "size" => 4,
                 "truncated" => false
               }
             } = Client.request(socket, "1", "files.read", %{"cwd" => root, "path" => "b.txt"})

      read = &Client.request(socket, "r", "files.read", Map.merge(%{"cwd" => root}, &1))

      assert %{"result" => %{"content" => "be", "truncated" => true}} =
               read.(%{"path" => "b.txt", "limit" => 2})

      assert %{"result" => %{"content" => "e\n", "truncated" => false}} =
               read.(%{"path" => "b.txt", "offset" => 2})

      # "aéé": an offset inside the first "é" starts at the next character.
      assert %{"result" => %{"content" => "é", "truncated" => false}} =
               read.(%{"path" => "src/u.txt", "offset" => 2})

      assert %{"result" => %{"content" => "", "truncated" => false}} =
               read.(%{"path" => "b.txt", "offset" => 99})
    end

    test "files.read refuses paths that leave the folder", %{root: root, socket: socket} do
      for {path, n} <- Enum.with_index(["../secret.txt", "src/../../x", "/etc/passwd", "link"]) do
        reply = Client.request(socket, "#{n}", "files.read", %{"cwd" => root, "path" => path})
        assert code(reply) == "bad_params", path
        assert reply["error"]["text"] =~ "leaves the folder"
      end

      missing = %{"cwd" => root, "path" => "nope.txt"}
      assert code(Client.request(socket, "m", "files.read", missing)) == "not_found"

      dir = %{"cwd" => root, "path" => "src"}
      assert code(Client.request(socket, "d", "files.read", dir)) == "not_found"

      bad = %{"cwd" => root, "path" => "b.txt", "offset" => "x"}
      assert code(Client.request(socket, "x", "files.read", bad)) == "bad_params"
    end
  end
end
