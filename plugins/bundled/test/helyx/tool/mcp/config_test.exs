defmodule Helyx.Tool.MCP.ConfigTest do
  # MCP config checks: file/JSON validation, server bounds, 16-server cap, and tool naming.
  use ExUnit.Case, async: true

  alias Helyx.Tool.MCP.Config

  @moduletag :tmp_dir

  defp write(dir, config, mode \\ 0o600) do
    path = Path.join(dir, "mcp.json")
    File.write!(path, if(is_binary(config), do: config, else: JSON.encode!(config)))
    File.chmod!(path, mode)
    path
  end

  defp servers(dir, map), do: Config.read(write(dir, %{"mcpServers" => map}))
  defp server(fields \\ %{}), do: Map.merge(%{"command" => "srv"}, fields)

  defp one(dir, fields, name \\ "s") do
    case servers(dir, %{name => server(fields)}) do
      {[server], []} -> server
      {[], [notice]} -> notice
    end
  end

  test "file and JSON checks: missing, perms, size, type, duplicate keys", %{tmp_dir: dir} do
    assert Config.read(Path.join(dir, "none.json")) == {[], []}
    assert Config.read(write(dir, ~s({"other": 1}))) == {[], []}

    valid = %{"mcpServers" => %{"s" => server()}}
    assert {[%Config{name: "s"}], []} = Config.read(write(dir, valid, 0o644))

    for mode <- [0o620, 0o602, 0o622] do
      assert {[], [notice]} = Config.read(write(dir, valid, mode))
      assert notice =~ "is writable by others; no MCP server starts"
    end

    encoded = JSON.encode!(valid)
    pad = &(encoded <> String.duplicate(" ", &1 - byte_size(encoded)))
    assert {[_], []} = Config.read(write(dir, pad.(65_536)))

    for {content, expected} <- [
          {pad.(65_537), "over the 65536-byte limit"},
          {<<"{", 255, "}">>, "binary file"},
          {~s({"mcpServers": {"s": {"command": "a"}, "s": {"command": "b"}}}), "repeats a key"},
          {~s({"mcpServers": {"s": {"command": "a", "env": {"A": "1", "A": "2"}}}}),
           "repeats a key"},
          {"{", "is not JSON"},
          {"[]", "is no JSON object"},
          {~s({"mcpServers": []}), "mcpServers that is no object"}
        ] do
      assert {[], [notice]} = Config.read(write(dir, content))
      assert notice =~ expected
    end

    # Folder mode comes from umask; set 0700 so the regular-file check runs first.
    File.chmod!(dir, 0o700)
    assert {[], [dir_notice]} = Config.read(dir)
    assert dir_notice =~ "not a regular file"

    assert {[], [long]} = Config.read(Path.join(dir, String.duplicate("d", 2_000)))
    assert long =~ "MCP config cannot be read: " and long =~ "; no MCP server starts: "
    assert byte_size(long) == 2_000
  end

  test "server names, echo truncation, object shape, transport, and fields", %{tmp_dir: dir} do
    for name <- ["a", "0", String.duplicate("a", 16), "a-b", "a1-"],
        do: assert(%Config{name: ^name} = one(dir, %{}, name))

    for name <- ["", String.duplicate("a", 17), "-a", "A", "a_b", "é", "a b", "a\nb"] do
      notice = one(dir, %{}, name)
      assert notice =~ "a name outside ^[a-z0-9][a-z0-9-]{0,15}$"
      refute notice =~ "\n"
    end

    notice = one(dir, %{}, String.duplicate("A", 100))
    assert notice =~ inspect(String.duplicate("A", 64))
    refute notice =~ String.duplicate("A", 65)

    assert {[], [non_obj]} = servers(dir, %{"s" => "srv"})
    assert non_obj =~ ~s(MCP server "s" skipped: not an object)

    assert %Config{command: "srv", args: [], env: empty} =
             one(dir, %{"type" => "stdio", "disabled" => false, "cwd" => "/x", "timeout" => 5})

    assert empty == %{}

    for fields <- [%{"url" => "http://x"}, %{"httpUrl" => "http://x"}, %{"type" => "sse"}],
        do: assert(one(dir, fields) =~ "Helyx speaks stdio only")

    assert one(dir, %{"disabled" => "yes"}) =~ "a disabled that is no boolean"

    at = String.duplicate("a", 4_096)
    utf8 = String.duplicate("é", 2_048)

    for cmd <- [at, "a", utf8], do: assert(%Config{command: ^cmd} = one(dir, %{"command" => cmd}))

    for cmd <- [at <> "a", utf8 <> "é", "", "a\0b", 7, nil, ["a"]],
        do: assert(one(dir, %{"command" => cmd}) =~ "skipped: ")

    assert {[], [_]} = servers(dir, %{"s" => %{}})

    args = List.duplicate("a", 64)
    assert %Config{args: ^args} = one(dir, %{"args" => args})
    assert %Config{args: [^utf8]} = one(dir, %{"args" => [utf8]})

    for bad <- [args ++ ["a"], [at <> "a"], ["a\0"], [1], "a", %{}],
        do: assert(one(dir, %{"args" => bad}) =~ "skipped: ")
  end

  test "env bounds and redaction of env values from notices", %{tmp_dir: dir} do
    env = Map.new(1..64, &{"V#{&1}", "v"})
    long = String.duplicate("A", 128)
    special = %{long => "x", "_a9" => "", "V" => String.duplicate("é", 2_048)}
    assert %Config{env: ^env} = one(dir, %{"env" => env})
    assert %Config{env: ^special} = one(dir, %{"env" => special})

    for bad <- [Map.put(env, "V65", "v"), []],
        do: assert(one(dir, %{"env" => bad}) =~ "an env that is no object of at most 64 pairs")

    for {name, value} <- [
          {long <> "A", "x"},
          {"9A", "x"},
          {"A-B", "x"},
          {"A", "secret\0value"},
          {"A", "secret" <> String.duplicate("s", 4_091)},
          {"A", 7}
        ] do
      notice = one(dir, %{"env" => %{name => value}})
      assert notice =~ "skipped: the env variable"
      refute notice =~ "secret"
    end
  end

  test "server cap: 16 by name order, skips disabled, keeps bad slots", %{tmp_dir: dir} do
    names = for n <- 1..20, do: "s#{String.pad_leading("#{n}", 2, "0")}"
    disabled = %{"a" => server(%{"disabled" => true}), "b" => %{"disabled" => true}}
    cfg17 = names |> Enum.take(17) |> Map.new(&{&1, server()}) |> Map.merge(disabled)
    {kept, [notice]} = servers(dir, cfg17)
    assert Enum.map(kept, & &1.name) == Enum.take(names, 16)
    assert notice == ~s(1 MCP servers over the cap of 16 were skipped: "s17")

    cfg20 = names |> Map.new(&{&1, server()}) |> Map.put("s01", server(%{"command" => ""}))
    {kept2, [bad, over]} = servers(dir, cfg20)
    assert Enum.map(kept2, & &1.name) == Enum.slice(names, 1, 15)
    assert bad =~ ~s(MCP server "s01" skipped)
    assert over =~ "4 MCP servers over the cap of 16 were skipped"

    {kept3, [capped]} = servers(dir, Map.new(1..1_500, &{"server-#{&1}", server()}))
    assert length(kept3) == 16 and byte_size(capped) == 2_000
  end

  test "tool_name/2 sanitizes characters and hashes names past 52 bytes" do
    assert Config.tool_name("gh", "create_issue") == "gh__create_issue"
    assert Config.tool_name("gh", "a.b c/é😀-Z9") == "gh__a_b_c___-Z9"
    assert Config.tool_name("gh", "") == "gh__"

    at = String.duplicate("t", 48)
    assert Config.tool_name("gh", at) == "gh__" <> at
    over = at <> "u"
    hash = :crypto.hash(:sha256, over) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    name = Config.tool_name("gh", over)
    assert name == binary_part("gh__" <> over, 0, 43) <> "_" <> hash
    assert byte_size(name) == 52 and Helyx.Tool.name?(name)

    # Past 52 bytes the hash uses the raw MCP name, keeping colliding sanitizations apart.
    long = String.duplicate("é", 60)
    refute Config.tool_name("gh", long) == Config.tool_name("gh", String.duplicate("è", 60))
    assert Config.tool_name("gh", "a.b") == Config.tool_name("gh", "a b")
    assert Helyx.Tool.name?(Config.tool_name("srv-name-16bytes", long))
  end
end

defmodule Helyx.Tool.MCP.ConfigPathTest do
  # Config.path/0 reads :helyx_plugins app env, so this module stays async: false.
  use ExUnit.Case, async: false

  alias Helyx.Tool.MCP.Config

  test "reads :mcp_config app env, else ~/.helyx/mcp.json" do
    config = Application.get_env(:helyx_plugins, :mcp_config)
    on_exit(fn -> Application.put_env(:helyx_plugins, :mcp_config, config) end)
    Application.delete_env(:helyx_plugins, :mcp_config)
    assert Config.path() == Path.join(System.user_home!(), ".helyx/mcp.json")
    Application.put_env(:helyx_plugins, :mcp_config, "/etc/helyx/mcp.json")
    assert Config.path() == "/etc/helyx/mcp.json"
  end
end
