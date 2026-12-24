defmodule Helyx.Tool.ProductTest do
  # Not async: configures global `:helyx_plugins` app env and exercises module reload.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]

  alias Helyx.{Message, ProductSupervisor, Session, Sessions}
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
    restore_env(:product_tool)
    root = Path.join(dir, "product_repo")
    File.mkdir_p!(Path.join(root, "lib"))
    %{root: root, dir: dir}
  end

  defp restore_env(key) do
    prev = Application.get_env(:helyx_plugins, key)

    on_exit(fn ->
      if prev == nil,
        do: Application.delete_env(:helyx_plugins, key),
        else: Application.put_env(:helyx_plugins, key, prev)
    end)
  end

  defp start_sup!(root, opts, id) do
    sup = start_supervised!({ProductSupervisor, opts}, id: id)
    Application.put_env(:helyx_plugins, :product_tool, supervisor: sup, root: root)
    sup
  end

  defp run(action, root), do: Product.run(%{"action" => action}, root)
  defp reload(path, root), do: Product.run(%{"action" => "reload", "path" => path}, root)

  defp write_mod(path, mod, body),
    do: File.write!(path, "defmodule #{inspect(mod)} do\n  def value, do: #{body}\nend\n")

  defp run_in_session(core, action, subscribe_opts) do
    model = "prod_#{System.unique_integer([:positive])}"
    call = %ToolCall{id: "p1", name: "product", arguments: %{"action" => action}}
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

  test "validates config/args/timeouts and governs supervisor lifecycle and errors", %{
    root: root
  } do
    Application.delete_env(:helyx_plugins, :product_tool)
    assert run("status", root) == {:error, "product tool is not configured"}
    assert Product.run(%{}, root) == {:error, "action is required"}

    assert run("bogus", root) ==
             {:error, "action must be one of status, reload, enter_safe_mode, restart_full"}

    assert Product.run(%{"action" => "status", "extra" => 1}, root) ==
             {:error, "extra is not an argument"}

    # Exiting with `:timeout` on receipt triggers GenServer's `{:timeout, _}` exit immediately.
    busy =
      spawn(fn ->
        receive do
          {:"$gen_call", _from, _req} -> exit(:timeout)
        after
          5_000 -> :ok
        end
      end)

    Application.put_env(:helyx_plugins, :product_tool, supervisor: busy, root: root)

    assert run("status", root) ==
             {:error, "product supervisor timed out (it may be busy compiling)"}

    # Full lifecycle: status -> enter_safe_mode -> status -> restart_full.
    state_file = Path.join(root, ".helyx/safe_mode")
    sup = start_sup!(root, [children: [Worker], state_file: state_file], :sup_ok)
    assert {:ok, status_json} = run("status", root)
    assert %{"mode" => "full", "running" => true} = status = JSON.decode!(status_json)
    refute Map.has_key?(status, "ejected")

    assert run("enter_safe_mode", root) == {:ok, "Entered safe mode."}
    assert File.regular?(state_file)
    assert {:ok, safe_json} = run("status", root)
    assert %{"mode" => "safe", "running" => false} = JSON.decode!(safe_json)

    assert run("restart_full", root) == {:ok, "Restarted in full mode."}
    refute File.exists?(state_file)
    assert %{mode: :full, running: true} = ProductSupervisor.status(sup)
    :ok = stop_supervised!(:sup_ok)

    # Child start failures surface cleanly from restart_full.
    start_sup!(root, [children: [BadWorker], safe_mode: true], :sup_bad)

    capture_log(fn ->
      assert {:error, "restart_full failed: " <> _} = run("restart_full", root)
    end)

    :ok = stop_supervised!(:sup_bad)

    # State-file write errors still enter safe mode in memory.
    bad_state_path = Path.join(root, "state_dir")
    File.mkdir_p!(bad_state_path)
    sup_dir = start_sup!(root, [children: [Worker], state_file: bad_state_path], :sup_dir)

    capture_log(fn ->
      assert {:error, "entered safe mode in memory, but failed to persist state: " <> _} =
               run("enter_safe_mode", root)
    end)

    assert %{mode: :safe, running: false} = ProductSupervisor.status(sup_dir)
  end

  test "reload updates .ex files under lib/, rejects bad paths, and formats compile errors", %{
    root: root,
    dir: dir
  } do
    mod = :"Elixir.ToolProductTest.Target#{System.unique_integer([:positive])}"
    rel_path = "lib/target.ex"
    abs_path = Path.join(root, rel_path)
    write_mod(abs_path, mod, 1)
    capture_io(:stderr, fn -> Code.compile_file(abs_path) end)

    on_exit(fn ->
      :code.purge(mod)
      :code.delete(mod)
    end)

    start_sup!(root, [safe_mode: true, namespace: ToolProductTest], :sup_reload)
    assert run("reload", root) == {:error, "path is required for reload"}

    # Reject outside-root traversal, escaping symlinks, non-.ex files, dirs, and FIFOs.
    outside = Path.join(dir, "escape.ex")
    outside_lib = Path.join(root, "config/config.ex")
    File.mkdir_p!(Path.dirname(outside_lib))
    File.write!(outside, "defmodule ToolProductTest.Escape do end\n")
    File.write!(outside_lib, "defmodule ToolProductTest.Config do end\n")
    File.write!(Path.join(root, "lib/notes.txt"), "hello")
    File.write!(Path.join(root, "lib/script.exs"), "1 + 1\n")
    File.ln_s!(outside, Path.join(root, "lib/escape_link.ex"))
    File.ln_s!(outside_lib, Path.join(root, "lib/config_link.ex"))
    {_, 0} = System.cmd("mkfifo", [Path.join(root, "lib/pipe.ex")])

    bad_paths = [
      outside
      | ~w(../escape.ex lib/escape_link.ex config/config.ex lib/config_link.ex
           lib/notes.txt lib/script.exs lib lib/pipe.ex)
    ]

    for bad <- bad_paths do
      assert reload(bad, root) == {:error, "path must be a regular .ex file under lib/"},
             "expected #{inspect(bad)} to be rejected"
    end

    # Valid reload via relative path and an in-lib symlink.
    File.ln_s!(abs_path, Path.join(root, "lib/alias_target.ex"))

    for {path, value} <- [{rel_path, 2}, {"lib/alias_target.ex", 3}] do
      write_mod(abs_path, mod, value)

      capture_io(:stderr, fn ->
        assert {:ok, text} = reload(path, root)
        assert text =~ inspect(mod)
      end)

      assert mod.value() == value
    end

    # Compile error keeps v3 loaded and formats {line, col} without a raw tuple.
    write_mod(abs_path, mod, "missing_fn()")

    capture_log(fn ->
      capture_io(:stderr, fn ->
        assert {:error, text} = reload(abs_path, root)
        assert text =~ "reload failed:"
        assert text =~ "missing_fn"
        assert text =~ ~r/line 2(?::\d+)?:/
        refute text =~ ~r/line \{/
      end)
    end)

    assert mod.value() == 3

    # Compiler crash never leaks stdout secrets into the chat error.
    secret = "sk-tool-crash-secret-4242"

    File.write!(
      abs_path,
      "defmodule #{inspect(mod)} do\n  IO.puts(#{inspect(secret)})\n  System.halt(2)\n  def value, do: 9\nend\n"
    )

    capture_log(fn ->
      assert {:error, text} = reload(abs_path, root)
      assert text =~ "status 2"
      refute text =~ secret
    end)

    assert mod.value() == 3

    # Missing compiler surfaces a clear diagnostic in the surviving chat.
    :ok = stop_supervised!(:sup_reload)

    start_sup!(
      root,
      [safe_mode: true, namespace: ToolProductTest, compiler: nil],
      :sup_no_compiler
    )

    capture_log(fn ->
      assert {:error, text} = reload(abs_path, root)
      assert text =~ "reload failed:" and text =~ "compiler"
    end)

    assert mod.value() == 3
  end

  test "Approval hook governs product actions without hardcoded prompts", %{root: root} do
    restore_env(:approval_hook)
    sup = start_sup!(root, [children: [Worker], safe_mode: true], :sup_approval)
    core = :"product_tool_approval_#{System.unique_integer([:positive])}"
    plugins = [Fake, Product, Helyx.Hook.Approval]
    start_supervised!({Helyx.Core, name: core, plugins: plugins}, id: core)

    # Under boundary-only dev defaults, restart_full runs without prompting.
    Application.put_env(:helyx_plugins, :approval_hook, Helyx.ProductAgent.approval_config(root))
    s1 = run_in_session(core, "restart_full", [])
    events = collect_until(:turn_end)
    assert of_type(events, :ask) == []
    assert tool_result(events) == {false, "Restarted in full mode."}
    assert %{mode: :full, running: true} = ProductSupervisor.status(sup)
    :ok = Sessions.stop(s1)

    # Tightening Approval with an explicit rule prompts on product calls.
    Application.put_env(:helyx_plugins, :approval_hook,
      default: :allow,
      rules: [[tool: "product", action: :ask]]
    )

    s2 = run_in_session(core, "enter_safe_mode", answers: true)
    [ask] = of_type(collect_until(:ask), :ask)
    assert ask.tool == "product"
    assert :ok = Session.answer(s2, ask.ask_id, %{"decision" => "deny"})
    assert {true, deny_text} = tool_result(collect_until(:turn_end))
    assert deny_text =~ "denied"
    assert %{mode: :full, running: true} = ProductSupervisor.status(sup)
  end
end
