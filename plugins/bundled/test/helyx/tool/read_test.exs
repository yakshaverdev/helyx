defmodule Helyx.Tool.ReadTest do
  use ExUnit.Case, async: true

  alias Helyx.Message.ToolCall
  alias Helyx.Test.ToolRunner

  test "bundled tool registry names and concurrency classification (#734, #735, #859)" do
    {:ok, modules} = :application.get_key(:helyx_plugins, :modules)

    tools =
      for module <- modules,
          Code.ensure_loaded!(module),
          Helyx.Tool in List.flatten(
            Keyword.get_values(module.module_info(:attributes), :behaviour)
          ),
          # The fixed tools: a tool source has no name.
          function_exported?(module, :name, 0),
          do: {module, %{name: module.name()}}

    names = MapSet.new(tools, fn {_module, spec} -> spec.name end)
    assert MapSet.subset?(MapSet.new(["bash", "edit", "read", "write"]), names)

    coordinator =
      ~w(schedule schedule_delete schedule_list session_create session_delegate session_read session_send
         session_wait subscription_delete subscription_list)

    assert Helyx.Tool.concurrent(tools) ==
             MapSet.new([
               "agent",
               "data_query",
               "find",
               "grep",
               "read",
               "render_html",
               "todo",
               "web_fetch" | coordinator
             ])

    assert Enum.sort(for({m, _} <- tools, function_exported?(m, :concurrent?, 0), do: m)) == [
             Helyx.Tool.Agent,
             Helyx.Tool.DataQuery,
             Helyx.Tool.Find,
             Helyx.Tool.Grep,
             Helyx.Tool.Read,
             Helyx.Tool.RenderHTML,
             Helyx.Tool.Schedule,
             Helyx.Tool.ScheduleDelete,
             Helyx.Tool.ScheduleList,
             Helyx.Tool.SessionCreate,
             Helyx.Tool.SessionDelegate,
             Helyx.Tool.SessionRead,
             Helyx.Tool.SessionSend,
             Helyx.Tool.SessionWait,
             Helyx.Tool.SubscriptionDelete,
             Helyx.Tool.SubscriptionList,
             Helyx.Tool.Todo,
             Helyx.Tool.WebFetch
           ]

    # Every bundled tool passes Core's tool spec name rule, including the pinned core tool set.
    core = :"core_names_#{System.unique_integer([:positive])}"
    plugins = [Helyx.Provider.Fake | Enum.map(tools, &elem(&1, 0))]
    start_supervised!({Helyx.Core, name: core, plugins: plugins}, id: :names_core)
    assert {:ok, specs} = Helyx.Tool.specs(core)
    spec_names = MapSet.new(specs, fn {_tool, spec} -> spec.name end)
    assert length(specs) == length(tools)

    assert MapSet.subset?(
             MapSet.new(
               ~w(agent bash edit find grep question read render_html request_secret skill todo tool_search web_fetch write)
             ),
             spec_names
           )
  end

  describe "read tool" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      core = :"core_#{System.unique_integer([:positive])}"
      start_supervised!({Helyx.Core, name: core, plugins: [Helyx.Provider.Fake, Helyx.Tool.Read]})

      %{
        run: fn args ->
          ToolRunner.run_tool(core, %ToolCall{id: "c", name: "read", arguments: args}, dir)
        end
      }
    end

    test "reads relative files, truncates long files, and paginates with offset cleanly", %{
      tmp_dir: dir,
      run: run
    } do
      File.write!(Path.join(dir, "a.txt"), "one\ntwo\nthree")
      File.write!(Path.join(dir, "long.txt"), Enum.map_join(1..5000, "\n", &to_string/1))

      result = run.(%{"path" => "a.txt"})
      refute result.is_error
      assert Helyx.Message.text(result) == "one\ntwo\nthree"

      # Null offset = line 1, valid offset, offset past EOF = empty, limit key ignored (#75).
      for {args, expected} <- [
            {%{"path" => "a.txt", "offset" => 2}, "two\nthree"},
            {%{"path" => "a.txt", "offset" => nil}, "one\ntwo\nthree"},
            {%{"path" => "a.txt", "offset" => 4}, ""},
            {%{"path" => "a.txt", "offset" => 10 ** 99}, ""},
            {%{"path" => "a.txt", "limit" => 1}, "one\ntwo\nthree"},
            {%{"path" => "a.txt", "limit" => "x"}, "one\ntwo\nthree"}
          ] do
        res = run.(args)
        refute res.is_error, inspect(args)
        assert Helyx.Message.text(res) == expected
      end

      # Head truncation and gap-free offset pagination with absolute line numbers.
      head = Helyx.Message.text(run.(%{"path" => "long.txt"}))
      assert String.starts_with?(head, "1\n2\n")

      assert String.ends_with?(
               head,
               "2000\n[truncated: showing lines 1-2000 of 5000; read again with offset 2001]"
             )

      mid = Helyx.Message.text(run.(%{"path" => "long.txt", "offset" => 2001}))
      assert String.starts_with?(mid, "2001\n")

      assert String.ends_with?(
               mid,
               "4000\n[truncated: showing lines 2001-4000 of 5000; read again with offset 4001]"
             )

      tail = Helyx.Message.text(run.(%{"path" => "long.txt", "offset" => 4001}))
      assert String.starts_with?(tail, "4001\n")
      assert String.ends_with?(tail, "\n5000")
    end

    test "rejects invalid args, bad offsets, missing/device/oversized/binary files", %{
      tmp_dir: dir,
      run: run
    } do
      File.write!(Path.join(dir, "raw.bin"), <<255, 254>>)
      File.write!(Path.join(dir, "big.bin"), :binary.copy(<<0>>, 10_485_761))

      # Bad offsets are validated before reading the file (#75, #79).
      for bad <- ["2", 2.0, 2.5, 0, -1, true, [2], %{"a" => 2}, -(10 ** 100 - 1)] do
        res = run.(%{"path" => "nope.txt", "offset" => bad})
        assert res.is_error
        assert Helyx.Message.text(res) =~ "offset must be an integer"
      end

      for {args, expected} <- [
            {%{}, "path is required"},
            {%{"path" => 1}, "path must be a string"},
            {%{"path" => "nope.txt"}, "cannot read nope.txt: no such file or directory"},
            {%{"path" => "/dev/zero"}, "cannot read /dev/zero: not a regular file (device)"},
            {%{"path" => "big.bin"}, "cannot read big.bin: over the 10485760-byte limit"},
            {%{"path" => "raw.bin"}, "cannot read raw.bin: binary file, 2 bytes"}
          ] do
        res = run.(args)
        assert res.is_error, inspect(args)
        assert Helyx.Message.text(res) == expected
      end
    end
  end
end
