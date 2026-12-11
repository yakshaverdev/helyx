defmodule Helyx.ProductSupervisorTest do
  # Server safe mode (ADR 0015 §8): product children run under their own
  # supervisor, a crash of them puts it in safe mode, and a hot reload
  # loads only code that compiles.
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias Helyx.ProductSupervisor

  @moduletag :tmp_dir

  # A product child that tells the test its pid.
  defmodule Worker do
    use Agent

    def start_link(test) do
      Agent.start_link(fn -> send(test, {:worker, self()}) end)
    end
  end

  defmodule BadStart do
    def child_spec(_arg), do: %{id: __MODULE__, start: {__MODULE__, :start_link, []}}
    def start_link, do: {:error, :boom}
  end

  defp start(opts) do
    me = self()

    opts =
      opts
      |> Keyword.put_new(:on_error, &send(me, {:product_error, &1}))
      |> Keyword.update(:children, [], fn children ->
        Enum.map(children, fn
          Worker -> {Worker, me}
          other -> other
        end)
      end)

    start_supervised!({ProductSupervisor, opts})
  end

  test "in safe mode no product child runs" do
    server = start(children: [Worker], safe_mode: true)

    assert ProductSupervisor.status(server) ==
             %{mode: :safe, running: false, children: [], last_error: nil}
  end

  test "in full mode the product children run" do
    server = start(children: [Worker])

    assert %{mode: :full, running: true, children: [Worker], last_error: nil} =
             ProductSupervisor.status(server)
  end

  test "a child that fails to start puts it in safe mode and reports the error" do
    log =
      capture_log(fn ->
        server = start(children: [Worker, BadStart])

        assert %{mode: :safe, running: false, children: [], last_error: error} =
                 ProductSupervisor.status(server)

        assert {:start_failed, _reason} = error
        assert_received {:product_error, {:start_failed, _reason}}
      end)

    assert log =~ "product supervisor"
  end

  test "a crash past the restart intensity leaves it alive, in safe mode" do
    capture_log(fn ->
      server = start(children: [Worker], max_restarts: 0)
      ref = Process.monitor(server)
      assert_receive {:worker, pid}

      Process.exit(pid, :kill)
      assert_receive {:product_error, {:crashed, :shutdown}}

      assert %{mode: :safe, running: false, last_error: {:crashed, :shutdown}} =
               ProductSupervisor.status(server)

      refute_received {:DOWN, ^ref, _, _, _}
    end)
  end

  test "a crash of on_error does not stop it" do
    capture_log(fn ->
      server = start(children: [BadStart], on_error: fn _error -> raise "bad callback" end)
      assert %{mode: :safe, last_error: {:start_failed, _}} = ProductSupervisor.status(server)
    end)
  end

  test "enter_safe_mode/1 stops the children and restart_full/1 starts them again" do
    server = start(children: [Worker])
    assert_receive {:worker, pid}

    assert ProductSupervisor.enter_safe_mode(server) == :ok
    refute Process.alive?(pid)
    assert %{mode: :safe, children: []} = ProductSupervisor.status(server)

    assert ProductSupervisor.restart_full(server) == :ok
    assert %{mode: :full, children: [Worker]} = ProductSupervisor.status(server)
    assert ProductSupervisor.restart_full(server) == :ok
  end

  test "restart_full/1 returns the error and stays safe when a child still fails" do
    capture_log(fn ->
      server = start(children: [BadStart], safe_mode: true)
      assert {:error, _reason} = ProductSupervisor.restart_full(server)
      assert %{mode: :safe, last_error: {:start_failed, _}} = ProductSupervisor.status(server)
    end)
  end

  describe "reload_module/2" do
    setup %{tmp_dir: dir} do
      module = :"Elixir.Helyx.ProductSupervisorTest.Reload#{System.unique_integer([:positive])}"
      path = Path.join(dir, "reload.ex")
      write = fn body -> File.write!(path, "defmodule #{inspect(module)} do\n#{body}\nend\n") end
      write.("def version, do: 1")
      capture_io(:stderr, fn -> Code.compile_file(path) end)
      on_exit(fn -> :code.purge(module) && :code.delete(module) end)
      %{module: module, path: path, write: write}
    end

    test "code that compiles replaces the module", ctx do
      server = start(safe_mode: true)
      ctx.write.("def version, do: 2")

      capture_io(:stderr, fn ->
        assert ProductSupervisor.reload_module(server, ctx.path) == {:ok, [ctx.module]}
      end)

      assert ctx.module.version() == 2
    end

    test "a syntax error leaves the old module loaded", ctx do
      server = start(safe_mode: true)
      ctx.write.("def version, do: (2")

      capture_log(fn ->
        assert {:error, {:syntax, _, _, _}} = ProductSupervisor.reload_module(server, ctx.path)
      end)

      assert ctx.module.version() == 1
      assert_received {:product_error, {:reload, {:syntax, _, _, _}}}
    end

    test "a compile error leaves the old module loaded", ctx do
      server = start(safe_mode: true)
      ctx.write.("def version, do: undefined_call()")

      capture_log(fn ->
        capture_io(:stderr, fn ->
          assert {:error, {:compile, [_ | _]}} =
                   ProductSupervisor.reload_module(server, ctx.path)
        end)
      end)

      assert ctx.module.version() == 1
    end

    test "a missing file is an error", %{tmp_dir: dir} do
      server = start(safe_mode: true)

      capture_log(fn ->
        assert ProductSupervisor.reload_module(server, Path.join(dir, "none.ex")) ==
                 {:error, :enoent}
      end)
    end
  end
end
