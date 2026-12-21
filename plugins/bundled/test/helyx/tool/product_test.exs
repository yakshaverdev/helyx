defmodule Helyx.Tool.ProductTest do
  # Not async: configures the global `:helyx_plugins, :product_tool` app env
  # and exercises `ProductSupervisor.reload_module/2`.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]

  alias Helyx.{Message, ProductSupervisor, Session}
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Tool.Product

  @moduletag :tmp_dir

  defmodule Worker do
    use Agent
    def start_link(_arg), do: Agent.start_link(fn -> :ok end)
  end

  defmodule BadWorker do
    def child_spec(_arg), do: %{id: __MODULE__, start: {__MODULE__, :start_link, []}}
    def start_link, do: {:error, :boom}
  end

  setup %{tmp_dir: dir} do
    prev = Application.get_env(:helyx_plugins, :product_tool)

    on_exit(fn ->
      if prev == nil,
        do: Application.delete_env(:helyx_plugins, :product_tool),
        else: Application.put_env(:helyx_plugins, :product_tool, prev)
    end)

    root = Path.join(dir, "product_repo")
    File.mkdir_p!(Path.join(root, "lib"))
    %{root: root, dir: dir}
  end

  defp configure(opts), do: Application.put_env(:helyx_plugins, :product_tool, opts)

  defp run_in_session(core, arguments, subscribe_opts) do
    model = "prod_#{System.unique_integer([:positive])}"
    call = %ToolCall{id: "p1", name: "product", arguments: arguments}
    :ok = Fake.script(core, model, [[call], ["Done."]])
    {:ok, session} = Session.start(core, model: "fake/#{model}")
    {:ok, _snapshot, _ref} = Session.subscribe(session, subscribe_opts)
    :ok = Session.prompt(session, "go")
    session
  end

  defp tool_result(events) do
    [%{message: message}] = of_type(events, :tool_execution_end)
    {message.is_error, Message.text(message)}
  end

  test "returns error when unconfigured or invalid arguments", %{root: root} do
    Application.delete_env(:helyx_plugins, :product_tool)
    assert {:error, "product tool is not configured"} = Product.run(%{"action" => "status"}, root)
    assert {:error, "action is required"} = Product.run(%{}, root)
    assert {:error, _} = Product.run(%{"action" => "bogus"}, root)
    assert {:error, _} = Product.run(%{"action" => "status", "extra" => 1}, root)
  end

  test "status, enter_safe_mode, and restart_full govern the supervisor", %{root: root} do
    state_file = Path.join(root, ".helyx/safe_mode")
    sup = start_supervised!({ProductSupervisor, children: [Worker], state_file: state_file})
    configure(supervisor: sup, root: root)

    assert {:ok, status_json} = Product.run(%{"action" => "status"}, root)
    status = JSON.decode!(status_json)
    assert status["mode"] == "full"
    assert status["running"] == true
    assert status["ejected"] == []

    assert {:ok, "Entered safe mode."} = Product.run(%{"action" => "enter_safe_mode"}, root)
    assert File.regular?(state_file)

    assert {:ok, safe_json} = Product.run(%{"action" => "status"}, root)
    assert %{"mode" => "safe", "running" => false} = JSON.decode!(safe_json)

    assert {:ok, "Restarted in full mode."} = Product.run(%{"action" => "restart_full"}, root)
    refute File.exists?(state_file)
    assert %{mode: :full, running: true} = ProductSupervisor.status(sup)
  end

  test "restart_full reports start errors cleanly", %{root: root} do
    sup = start_supervised!({ProductSupervisor, children: [BadWorker], safe_mode: true})
    configure(supervisor: sup, root: root)

    capture_log(fn ->
      assert {:error, "restart_full failed: " <> _} =
               Product.run(%{"action" => "restart_full"}, root)
    end)
  end

  test "reload reloads valid .ex files under lib/, rejects escapes/non-.ex/special files, and formats compile errors",
       %{
         root: root,
         dir: dir
       } do
    mod = :"Elixir.ToolProductTest.Target#{System.unique_integer([:positive])}"
    rel_path = "lib/target.ex"
    abs_path = Path.join(root, rel_path)

    File.write!(abs_path, """
    defmodule #{inspect(mod)} do
      def value, do: 1
    end
    """)

    capture_io(:stderr, fn -> Code.compile_file(abs_path) end)

    on_exit(fn ->
      :code.purge(mod)
      :code.delete(mod)
    end)

    sup = start_supervised!({ProductSupervisor, safe_mode: true, namespace: ToolProductTest})
    configure(supervisor: sup, root: root)

    # Missing path argument.
    assert {:error, "path is required for reload"} = Product.run(%{"action" => "reload"}, root)

    # Reject outside-root traversal, absolute outside path, symlinks escaping lib/,
    # non-.ex files, directories, and FIFOs.
    outside = Path.join(dir, "escape.ex")
    File.write!(outside, "defmodule ToolProductTest.Escape do end\n")
    link_outside = Path.join(root, "lib/escape_link.ex")
    File.ln_s!(outside, link_outside)

    config_dir = Path.join(root, "config")
    File.mkdir_p!(config_dir)
    outside_lib = Path.join(config_dir, "config.ex")
    File.write!(outside_lib, "defmodule ToolProductTest.Config do end\n")
    link_config = Path.join(root, "lib/config_link.ex")
    File.ln_s!(outside_lib, link_config)

    non_ex = Path.join(root, "lib/notes.txt")
    File.write!(non_ex, "hello")
    exs_file = Path.join(root, "lib/script.exs")
    File.write!(exs_file, "1 + 1\n")

    fifo_path = Path.join(root, "lib/pipe.ex")
    {_, 0} = System.cmd("mkfifo", [fifo_path])

    for bad <- [
          "../escape.ex",
          outside,
          "lib/escape_link.ex",
          "config/config.ex",
          "lib/config_link.ex",
          "lib/notes.txt",
          "lib/script.exs",
          "lib",
          "lib/pipe.ex"
        ] do
      assert {:error, "path must be a regular .ex file under lib/"} =
               Product.run(%{"action" => "reload", "path" => bad}, root),
             "expected #{inspect(bad)} to be rejected"
    end

    # Valid reload via relative path.
    File.write!(abs_path, """
    defmodule #{inspect(mod)} do
      def value, do: 2
    end
    """)

    capture_io(:stderr, fn ->
      assert {:ok, text} = Product.run(%{"action" => "reload", "path" => rel_path}, root)
      assert text =~ inspect(mod)
    end)

    assert mod.value() == 2

    # Valid reload via a symlink that stays inside lib/ (passes validated realpath).
    inner_link = Path.join(root, "lib/alias_target.ex")
    File.ln_s!(abs_path, inner_link)

    File.write!(abs_path, """
    defmodule #{inspect(mod)} do
      def value, do: 3
    end
    """)

    capture_io(:stderr, fn ->
      assert {:ok, text} =
               Product.run(%{"action" => "reload", "path" => "lib/alias_target.ex"}, root)

      assert text =~ inspect(mod)
    end)

    assert mod.value() == 3

    # Compile error leaves v3 loaded and formats {line, col} cleanly (no raw tuple).
    File.write!(abs_path, """
    defmodule #{inspect(mod)} do
      def value, do: missing_fn()
    end
    """)

    capture_log(fn ->
      capture_io(:stderr, fn ->
        assert {:error, text} = Product.run(%{"action" => "reload", "path" => abs_path}, root)
        assert text =~ "reload failed:"
        assert text =~ "missing_fn"
        assert text =~ ~r/line 2(?::\d+)?:/
        refute text =~ ~r/line \{/
      end)
    end)

    assert mod.value() == 3
  end

  test "status surfaces invalid ejected.json and enter_safe_mode surfaces state_file errors", %{
    root: root
  } do
    bad_state_path = Path.join(root, "state_dir")
    File.mkdir_p!(bad_state_path)
    File.mkdir_p!(Path.join(root, ".helyx"))
    File.write!(Path.join(root, ".helyx/ejected.json"), "{broken json")

    sup = start_supervised!({ProductSupervisor, children: [Worker], state_file: bad_state_path})
    configure(supervisor: sup, root: root)

    assert {:ok, status_json} = Product.run(%{"action" => "status"}, root)
    status = JSON.decode!(status_json)
    assert status["ejected"] == nil
    assert is_binary(status["ejected_error"])
    assert status["ejected_error"] =~ ".helyx/ejected.json is invalid"

    capture_log(fn ->
      assert {:error, "entered safe mode in memory, but failed to persist state: " <> _} =
               Product.run(%{"action" => "enter_safe_mode"}, root)
    end)

    assert %{mode: :safe, running: false} = ProductSupervisor.status(sup)
  end

  test "status returns a clean timeout error when the supervisor is busy", %{root: root} do
    busy =
      spawn_link(fn ->
        receive do
          :never_sent -> :ok
        end
      end)

    configure(supervisor: busy, root: root)

    assert {:error, "product supervisor timed out (it may be busy compiling)"} =
             Product.run(%{"action" => "status"}, root)

    Process.unlink(busy)
    Process.exit(busy, :kill)
  end

  test "eject requires human approval over the wire (denied without client, denied on decline, allowed on approve)",
       %{root: root, dir: dir} do
    source = Path.join(dir, "bare_read.ex")
    File.write!(source, "defmodule Helyx.Tool.Read do\n  def marker, do: :ejected\nend\n")

    sup = start_supervised!({ProductSupervisor, safe_mode: true})
    configure(supervisor: sup, root: root, pieces: %{"tool/read" => source})

    core = :"product_tool_eject_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake, Product]}, id: core)

    # 1. Missing piece argument fails before ask.
    assert {:error, "piece is required for eject"} = Product.run(%{"action" => "eject"}, root)

    # 2. No answering client attached -> denied immediately.
    run_in_session(core, %{"action" => "eject", "piece" => "tool/read"}, [])
    assert {true, text} = tool_result(collect_until(:turn_end))
    assert text =~ "eject denied"
    refute Helyx.Eject.ejected?(root, "tool/read")

    # 3. Answering client declines -> denied.
    session_deny =
      run_in_session(core, %{"action" => "eject", "piece" => "tool/read"}, answers: true)

    [ask_deny] = of_type(collect_until(:ask), :ask)
    assert ask_deny.tool == "product"
    assert ask_deny.request["kind"] == "approval"
    assert {:ok, _} = Helyx.UIBlock.check(ask_deny.request)
    assert :ok = Session.answer(session_deny, ask_deny.ask_id, %{"decision" => "deny"})
    assert {true, deny_text} = tool_result(collect_until(:turn_end))
    assert deny_text =~ "eject denied"
    refute Helyx.Eject.ejected?(root, "tool/read")

    # 4. Answering client approves -> eject succeeds and appears in status.
    session_allow =
      run_in_session(core, %{"action" => "eject", "piece" => "tool/read"}, answers: true)

    [ask_allow] = of_type(collect_until(:ask), :ask)
    assert :ok = Session.answer(session_allow, ask_allow.ask_id, %{"decision" => "allow"})
    assert {false, ok_text} = tool_result(collect_until(:turn_end))
    assert ok_text =~ "Ejected tool/read"
    assert Helyx.Eject.ejected?(root, "tool/read")

    assert {:ok, status_json} = Product.run(%{"action" => "status"}, root)
    assert %{"ejected" => ["tool/read"]} = JSON.decode!(status_json)
  end
end
