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

  defp start(opts, id \\ ProductSupervisor) do
    me = self()

    opts =
      opts
      |> Keyword.put_new(:on_error, &send(me, {:product_error, &1}))
      |> Keyword.update(:children, [], fn
        children when is_list(children) ->
          Enum.map(children, fn
            Worker -> {Worker, me}
            other -> other
          end)

        factory ->
          factory
      end)

    start_supervised!({ProductSupervisor, opts}, id: id)
  end

  defmodule ProbeTool do
    @behaviour Helyx.Tool

    @impl true
    def name, do: "probe_tool"

    @impl true
    def description, do: "Probe product tool."

    @impl true
    def parameters, do: %{"type" => "object", "properties" => %{}}

    @impl true
    def run(_args, _cwd), do: {:ok, "probe ran"}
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

  defmodule SlowStopWorker do
    use GenServer
    def start_link(test), do: GenServer.start_link(__MODULE__, test)
    @impl true
    def init(test),
      do:
        (
          Process.flag(:trap_exit, true)
          send(test, {:slow, self()})
          {:ok, test}
        )

    @impl true
    def terminate(_reason, _state), do: Process.sleep(60)
  end

  defmodule RaisingWorker do
    use GenServer
    def start_link(test), do: GenServer.start_link(__MODULE__, test)
    @impl true
    def init(test),
      do:
        (
          send(test, {:raiser, self()})
          {:ok, test}
        )

    @impl true
    def handle_cast({:boom, secret}, _state), do: raise("missing col (#{secret})")
    def handle_cast(:bad_clause, _state), do: Function.identity(:bad) |> elem(0)
  end

  defmodule DupWriteTool do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "write"
    @impl true
    def description, do: "Duplicates Helyx.Tool.Write."
    @impl true
    def parameters, do: %{"type" => "object", "properties" => %{}}
    @impl true
    def run(_args, _cwd), do: {:ok, "dup"}
  end

  test "concurrent status/1 survives child crash and records sanitized frame; safe_mode_reason and duplicate tools are enforced",
       %{tmp_dir: dir} do
    state_file = Path.join(dir, ".helyx/concurrent_safe_mode")
    me = self()
    secret = "sk-secret-crash-1234"

    capture_log(fn ->
      server =
        start(
          [
            children: [{SlowStopWorker, me}, {RaisingWorker, me}],
            max_restarts: 1,
            state_file: state_file
          ],
          :concurrent_status_ps
        )

      assert_receive {:slow, _}
      assert_receive {:raiser, raiser1}
      GenServer.cast(raiser1, {:boom, secret})
      assert_receive {:raiser, raiser2}
      GenServer.cast(raiser2, :bad_clause)

      tasks =
        for _ <- 1..3 do
          Task.async(fn ->
            for _ <- 1..10,
                do:
                  (
                    ProductSupervisor.status(server)
                    Process.sleep(2)
                  )
          end)
        end

      assert_receive {:product_error, {:crashed, {:child, RaisingWorker, {:badarg, _}}}}, 2_000

      Enum.each(tasks, &Task.await(&1, 5_000))
      summary = ProductSupervisor.format_error(ProductSupervisor.status(server).last_error)
      assert summary =~ "RaisingWorker" and summary =~ ":badarg" and summary =~ "handle_cast/2"
      refute summary =~ secret
      assert File.regular?(state_file)
    end)

    # safe_mode_reason survives with state_file: nil; enter_safe_mode from full resets stale reload error to "manual".
    in_mem =
      start([safe_mode: true, safe_mode_reason: "boot_err", state_file: nil], :in_mem_reason_ps)

    assert ProductSupervisor.status(in_mem).last_error == "boot_err"
    assert :ok = ProductSupervisor.restart_full(in_mem)

    capture_log(fn ->
      assert {:error, :enoent} =
               ProductSupervisor.reload_module(in_mem, Path.join(dir, "nope.ex"))
    end)

    assert :ok = ProductSupervisor.enter_safe_mode(in_mem)
    assert ProductSupervisor.status(in_mem).last_error == "manual"

    # Duplicate tool names are rejected both statically and on restart_full.
    assert {:error, {:duplicate_tool_name, "write"}} =
             ProductSupervisor.validate_plugins([
               Helyx.Provider.Fake,
               Helyx.Tool.Write,
               DupWriteTool
             ])

    core = :"ps_dup_core_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core, name: core, plugins: [Helyx.Provider.Fake, Helyx.Tool.Write, DupWriteTool]}
    )

    dup_ps = start([core: core, product_plugins: [DupWriteTool], safe_mode: true], :dup_tool_ps)

    capture_log(fn ->
      assert {:error, {:duplicate_tool_name, "write"}} = ProductSupervisor.restart_full(dup_ps)
    end)

    assert ProductSupervisor.status(dup_ps).mode == :safe
    refute DupWriteTool in Helyx.Core.plugins(core, Helyx.Tool)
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

  test "bare start with safe_mode: true skips evaluating a broken child factory" do
    factory = fn -> raise "broken child factory" end
    server = start(children: factory, safe_mode: true)

    assert ProductSupervisor.status(server) ==
             %{mode: :safe, running: false, children: [], last_error: nil}

    capture_log(fn ->
      assert {:error,
              {:children_failed, {:exception, %RuntimeError{message: "broken child factory"}}}} =
               ProductSupervisor.restart_full(server)
    end)

    assert %{mode: :safe, running: false, last_error: {:start_failed, {:children_failed, _}}} =
             ProductSupervisor.status(server)
  end

  test "full start catches a raising child factory and disables product plugins in Core" do
    core = :"ps_factory_core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Helyx.Provider.Fake, ProbeTool]})

    capture_log(fn ->
      server =
        start(
          core: core,
          product_plugins: [ProbeTool],
          children: fn -> raise "factory exploded" end
        )

      assert %{mode: :safe, running: false, last_error: {:start_failed, {:children_failed, _}}} =
               ProductSupervisor.status(server)
    end)

    refute ProbeTool in Helyx.Core.plugins(core, Helyx.Tool)
  end

  test "enter_safe_mode/1 and crashes disable product plugins in Core; restart_full/1 re-enables them" do
    core = :"ps_safe_core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Helyx.Provider.Fake, ProbeTool]})

    server = start(core: core, product_plugins: [ProbeTool], children: [Worker], max_restarts: 0)
    assert_receive {:worker, pid}
    assert ProbeTool in Helyx.Core.plugins(core, Helyx.Tool)

    # Crash past restart intensity -> enters safe mode AND disables ProbeTool.
    capture_log(fn ->
      Process.exit(pid, :kill)
      assert_receive {:product_error, {:crashed, :shutdown}}
    end)

    assert %{mode: :safe} = ProductSupervisor.status(server)
    refute ProbeTool in Helyx.Core.plugins(core, Helyx.Tool)

    # Restart full -> re-enables ProbeTool.
    assert :ok = ProductSupervisor.restart_full(server)
    assert_receive {:worker, _pid2}
    assert ProbeTool in Helyx.Core.plugins(core, Helyx.Tool)

    # Explicit enter_safe_mode -> disables ProbeTool again.
    assert :ok = ProductSupervisor.enter_safe_mode(server)
    refute ProbeTool in Helyx.Core.plugins(core, Helyx.Tool)
  end

  describe "reload_module/2" do
    setup %{tmp_dir: dir} do
      module = :"Elixir.FakeProduct.Reload#{System.unique_integer([:positive])}"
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

    test "failed compile in a multi-module file never leaks a brand-new first module into the live VM",
         %{tmp_dir: dir} do
      server = start(safe_mode: true)
      suffix = System.unique_integer([:positive])
      mod_a = :"Elixir.FakeProduct.AtomicNewA#{suffix}"
      mod_b = :"Elixir.FakeProduct.AtomicNewB#{suffix}"

      on_exit(fn ->
        for mod <- [mod_a, mod_b] do
          :code.purge(mod)
          :code.delete(mod)
        end
      end)

      batch_path = Path.join(dir, "atomic_new.ex")

      # ModB calls ModA at compile time so BEAM would auto-load ModA from the
      # temp compile dir if compilation were not cleaned up atomically.
      File.write!(batch_path, """
      defmodule #{inspect(mod_a)} do
        def version, do: 1
      end

      defmodule #{inspect(mod_b)} do
        @v #{inspect(mod_a)}.version()
        def broken, do: {@v, undefined_call()}
      end
      """)

      before_paths = :code.get_path()

      capture_log(fn ->
        capture_io(:stderr, fn ->
          assert {:error, {:compile, [_ | _]}} =
                   ProductSupervisor.reload_module(server, batch_path)
        end)
      end)

      assert :code.is_loaded(mod_a) == false
      assert :code.is_loaded(mod_b) == false
      assert :code.get_path() -- before_paths == []
    end

    test "failed compile in a multi-module file leaves an already-loaded first module untouched",
         %{tmp_dir: dir} = ctx do
      server = start(safe_mode: true)
      mod_b = :"Elixir.FakeProduct.AtomicExistingB#{System.unique_integer([:positive])}"

      on_exit(fn ->
        :code.purge(mod_b)
        :code.delete(mod_b)
      end)

      batch_path = Path.join(dir, "atomic_existing.ex")

      File.write!(batch_path, """
      defmodule #{inspect(ctx.module)} do
        def version, do: 2
      end

      defmodule #{inspect(mod_b)} do
        @v #{inspect(ctx.module)}.version()
        def broken, do: {@v, undefined_call()}
      end
      """)

      capture_log(fn ->
        capture_io(:stderr, fn ->
          assert {:error, {:compile, [_ | _]}} =
                   ProductSupervisor.reload_module(server, batch_path)
        end)
      end)

      assert ctx.module.version() == 1
      assert :code.is_loaded(mod_b) == false
    end

    test "failed compile in a macro/struct multi-module file cleans up lazily loaded first module",
         %{tmp_dir: dir} do
      server = start(safe_mode: true)
      suffix = System.unique_integer([:positive])
      mod_a = :"Elixir.FakeProduct.MacroStructA#{suffix}"
      mod_b = :"Elixir.FakeProduct.MacroStructB#{suffix}"

      on_exit(fn ->
        for mod <- [mod_a, mod_b] do
          :code.purge(mod)
          :code.delete(mod)
        end
      end)

      batch_path = Path.join(dir, "macro_struct_fail.ex")

      File.write!(batch_path, """
      defmodule #{inspect(mod_a)} do
        defstruct [:value]
        defmacro double(x), do: quote(do: unquote(x) * 2)
      end

      defmodule #{inspect(mod_b)} do
        require #{inspect(mod_a)}

        def build do
          %#{inspect(mod_a)}{value: #{inspect(mod_a)}.double(21)}
        end

        def broken, do: undefined_call()
      end
      """)

      before_paths = :code.get_path()

      capture_log(fn ->
        capture_io(:stderr, fn ->
          assert {:error, {:compile, [_ | _]}} =
                   ProductSupervisor.reload_module(server, batch_path)
        end)
      end)

      assert :code.is_loaded(mod_a) == false
      assert :code.is_loaded(mod_b) == false
      assert :code.get_path() -- before_paths == []
    end

    test "failed compile with an already-loaded struct module in the same file keeps v1 loaded and cleans up new modules",
         %{tmp_dir: dir} do
      server = start(safe_mode: true)
      suffix = System.unique_integer([:positive])
      struct_mod = :"Elixir.FakeProduct.ExistingStruct#{suffix}"
      user_mod = :"Elixir.FakeProduct.StructUser#{suffix}"
      broken_mod = :"Elixir.FakeProduct.StructBroken#{suffix}"

      on_exit(fn ->
        for mod <- [broken_mod, user_mod, struct_mod] do
          :code.purge(mod)
          :code.delete(mod)
        end
      end)

      v1_path = Path.join(dir, "struct_v1.ex")

      File.write!(v1_path, """
      defmodule #{inspect(struct_mod)} do
        defstruct value: :v1
        def version, do: 1
      end
      """)

      capture_io(:stderr, fn -> Code.compile_file(v1_path) end)
      assert struct_mod.version() == 1
      assert struct!(struct_mod) == %{__struct__: struct_mod, value: :v1}

      batch_path = Path.join(dir, "struct_v2_fail.ex")

      File.write!(batch_path, """
      defmodule #{inspect(struct_mod)} do
        defstruct value: :v2
        def version, do: 2
      end

      defmodule #{inspect(user_mod)} do
        def build, do: %#{inspect(struct_mod)}{}
        defmacro tag, do: :from_user
      end

      defmodule #{inspect(broken_mod)} do
        require #{inspect(user_mod)}
        @t #{inspect(user_mod)}.tag()
        def broken, do: {@t, undefined_call()}
      end
      """)

      capture_log(fn ->
        capture_io(:stderr, fn ->
          assert {:error, {:compile, [_ | _]}} =
                   ProductSupervisor.reload_module(server, batch_path)
        end)
      end)

      assert :code.is_loaded(struct_mod) != false
      assert struct_mod.version() == 1
      assert struct!(struct_mod) == %{__struct__: struct_mod, value: :v1}
      assert :code.is_loaded(user_mod) == false
      assert :code.is_loaded(broken_mod) == false
    end

    test "a missing file is an error", %{tmp_dir: dir} do
      server = start(safe_mode: true)

      capture_log(fn ->
        assert ProductSupervisor.reload_module(server, Path.join(dir, "none.ex")) ==
                 {:error, :enoent}
      end)
    end

    test "refuses reload cleanly when old code is still referenced by a live process", ctx do
      server = start(safe_mode: true)

      ctx.write.("""
      def version, do: 1
      def hold(test) do
        send(test, {:holding, self()})
        receive do
          :release -> :released
        end
      end
      """)

      capture_io(:stderr, fn ->
        assert {:ok, [mod]} = ProductSupervisor.reload_module(server, ctx.path)
        assert mod == ctx.module
      end)

      # Hold a process inside version 1.
      me = self()
      holder = spawn(fn -> ctx.module.hold(me) end)
      ref = Process.monitor(holder)
      assert_receive {:holding, ^holder}

      # Reload to version 2: version 1 becomes old code, holder stays alive.
      ctx.write.("def version, do: 2")

      capture_io(:stderr, fn ->
        assert {:ok, [mod]} = ProductSupervisor.reload_module(server, ctx.path)
        assert mod == ctx.module
      end)

      assert ctx.module.version() == 2
      assert Process.alive?(holder)

      # Attempt reload to version 3 while holder is still in version 1 (old code):
      # must refuse cleanly without killing holder and leave version 2 active.
      ctx.write.("def version, do: 3")

      capture_log(fn ->
        capture_io(:stderr, fn ->
          assert {:error, {:old_code_in_use, [mod]}} =
                   ProductSupervisor.reload_module(server, ctx.path)

          assert mod == ctx.module
        end)
      end)

      assert Process.alive?(holder)
      refute_received {:DOWN, ^ref, :process, ^holder, _}
      assert ctx.module.version() == 2

      # Release the holder so old code can be soft-purged, then reload succeeds.
      send(holder, :release)
      assert_receive {:DOWN, ^ref, :process, ^holder, :normal}

      capture_io(:stderr, fn ->
        assert {:ok, [mod]} = ProductSupervisor.reload_module(server, ctx.path)
        assert mod == ctx.module
      end)

      assert ctx.module.version() == 3
    end

    test "atomic load rejects a batch with @on_load without loading the first module or crashing",
         %{tmp_dir: dir} = ctx do
      server = start(safe_mode: true)
      server_ref = Process.monitor(server)

      on_load_mod =
        :"Elixir.FakeProduct.OnLoad#{System.unique_integer([:positive])}"

      on_exit(fn ->
        :code.purge(on_load_mod)
        :code.delete(on_load_mod)
      end)

      batch_path = Path.join(dir, "batch.ex")

      File.write!(batch_path, """
      defmodule #{inspect(ctx.module)} do
        def version, do: 2
      end

      defmodule #{inspect(on_load_mod)} do
        @on_load :init
        def init, do: :ok
      end
      """)

      capture_log(fn ->
        capture_io(:stderr, fn ->
          assert {:error, {:load, reasons}} = ProductSupervisor.reload_module(server, batch_path)
          assert {on_load_mod, :on_load_not_allowed} in reasons
        end)
      end)

      # Supervisor stays alive, first module stays at version 1, second module is not loaded.
      assert Process.alive?(server)
      refute_received {:DOWN, ^server_ref, :process, ^server, _}
      assert ctx.module.version() == 1
      refute :code.is_loaded(on_load_mod)
    end

    test "guarded compilation prevents @compile @opts autoload from mutating live code on batch failure",
         %{tmp_dir: dir} = ctx do
      server = start(safe_mode: true)

      broken_mod =
        :"Elixir.FakeProduct.Broken#{System.unique_integer([:positive])}"

      batch_path = Path.join(dir, "autoload_batch.ex")

      File.write!(batch_path, """
      defmodule #{inspect(ctx.module)} do
        @opts [autoload: true]
        @compile @opts
        def version, do: 2
      end

      defmodule #{inspect(broken_mod)} do
        def broken, do: undefined_call()
      end
      """)

      capture_log(fn ->
        capture_io(:stderr, fn ->
          assert {:error, {:compile, [_ | _]}} =
                   ProductSupervisor.reload_module(server, batch_path)
        end)
      end)

      assert ctx.module.version() == 1
    end

    test "blocks a trailing @before_compile callback that injects autoload via Module.put_attribute/3",
         %{tmp_dir: dir} = ctx do
      server = start(safe_mode: true)
      suffix = System.unique_integer([:positive])
      inj_mod = :"Elixir.FakeProduct.BeforeInj#{suffix}"
      inj_path = Path.join(dir, "before_inj.ex")

      File.write!(inj_path, """
      defmodule #{inspect(inj_mod)} do
        defmacro __before_compile__(env) do
          Module.put_attribute(env.module, :compile, {:autoload, true})
          :ok
        end
      end
      """)

      capture_io(:stderr, fn -> Code.compile_file(inj_path) end)

      on_exit(fn ->
        :code.purge(inj_mod)
        :code.delete(inj_mod)
      end)

      batch_path = Path.join(dir, "before_compile_autoload.ex")

      File.write!(batch_path, """
      defmodule #{inspect(ctx.module)} do
        def version, do: 2
        @before_compile #{inspect(inj_mod)}
      end
      """)

      capture_log(fn ->
        capture_io(:stderr, fn ->
          assert {:error, {:compile, [_ | _]}} =
                   ProductSupervisor.reload_module(server, batch_path)
        end)
      end)

      assert ctx.module.version() == 1
    end

    test "serializes concurrent reloads across supervisors so the autoload guard is never cleared",
         %{tmp_dir: dir} = ctx do
      server1 = start(safe_mode: true)

      server2 =
        start_supervised!(
          Supervisor.child_spec({ProductSupervisor, safe_mode: true}, id: :ps_concurrent_2)
        )

      suffix = System.unique_integer([:positive])
      other_mod = :"Elixir.FakeProduct.ConcurrentOther#{suffix}"
      other_path = Path.join(dir, "concurrent_other.ex")
      slow_autoload_path = Path.join(dir, "slow_autoload.ex")

      on_exit(fn ->
        :code.purge(other_mod)
        :code.delete(other_mod)
      end)

      File.write!(slow_autoload_path, """
      defmodule #{inspect(ctx.module)} do
        Process.sleep(100)
        @opts [autoload: true]
        @compile @opts
        def version, do: 2
      end
      """)

      File.write!(other_path, """
      defmodule #{inspect(other_mod)} do
        def ok, do: :ok
      end
      """)

      capture_log(fn ->
        capture_io(:stderr, fn ->
          t1 = Task.async(fn -> ProductSupervisor.reload_module(server1, slow_autoload_path) end)
          t2 = Task.async(fn -> ProductSupervisor.reload_module(server2, other_path) end)

          assert {:error, {:compile, [_ | _]}} = Task.await(t1, 10_000)
          assert {:ok, [^other_mod]} = Task.await(t2, 10_000)
        end)
      end)

      assert ctx.module.version() == 1
    end

    test "reloaded modules see earlier in-memory reloads and Application.compile_env/3",
         %{tmp_dir: dir} do
      server = start(safe_mode: true)
      suffix = System.unique_integer([:positive])
      struct_mod = :"Elixir.FakeProduct.StructA#{suffix}"
      user_mod = :"Elixir.FakeProduct.StructB#{suffix}"
      env_key = :"ps_reload_compile_env_#{suffix}"

      Application.put_env(:helyx_plugins, env_key, :configured_value)

      on_exit(fn ->
        Application.delete_env(:helyx_plugins, env_key)

        for mod <- [user_mod, struct_mod] do
          :code.purge(mod)
          :code.delete(mod)
        end
      end)

      a_path = Path.join(dir, "a.ex")
      b_path = Path.join(dir, "b.ex")

      File.write!(a_path, """
      defmodule #{inspect(struct_mod)} do
        defstruct [:value]
      end
      """)

      File.write!(b_path, """
      defmodule #{inspect(user_mod)} do
        @cfg Application.compile_env(:helyx_plugins, #{inspect(env_key)}, :default_value)
        @mix_env Mix.env()
        def make(v), do: %#{inspect(struct_mod)}{value: {v, @cfg, @mix_env}}
      end
      """)

      capture_io(:stderr, fn ->
        assert {:ok, [^struct_mod]} = ProductSupervisor.reload_module(server, a_path)
        assert {:ok, [^user_mod]} = ProductSupervisor.reload_module(server, b_path)
      end)

      assert user_mod.make(42) == struct!(struct_mod, value: {42, :configured_value, :test})
    end

    test "aborts a hanging compile after compile_timeout_ms without wedging the supervisor",
         %{tmp_dir: dir} do
      # The same deadline must allow the successful retry under load.
      server = start(safe_mode: true, compile_timeout_ms: 2_000)
      hang_mod = :"Elixir.FakeProduct.Hang#{System.unique_integer([:positive])}"
      hang_path = Path.join(dir, "hang.ex")

      File.write!(hang_path, """
      defmodule #{inspect(hang_mod)} do
        Process.sleep(60_000)
        def ok, do: :ok
      end
      """)

      capture_log(fn ->
        assert {:error, :compile_timeout} = ProductSupervisor.reload_module(server, hang_path)
      end)

      assert Process.alive?(server)
      assert %{mode: :safe} = ProductSupervisor.status(server)
      refute :code.is_loaded(hang_mod)

      # Compiler workers were killed cleanly so an immediate retry of the same module succeeds.
      on_exit(fn ->
        :code.purge(hang_mod)
        :code.delete(hang_mod)
      end)

      File.write!(hang_path, """
      defmodule #{inspect(hang_mod)} do
        def ok, do: :fixed
      end
      """)

      capture_io(:stderr, fn ->
        assert {:ok, [^hang_mod]} = ProductSupervisor.reload_module(server, hang_path)
      end)

      assert hang_mod.ok() == :fixed
    end

    test "enters safe mode when a child spec raises during Supervisor.start_link" do
      {server, _log} =
        with_log(fn ->
          start(children: fn -> [Helyx.ProductSupervisorTest.NonexistentChildModule] end)
        end)

      assert Process.alive?(server)
      assert %{mode: :safe, running: false} = ProductSupervisor.status(server)
    end

    test "refuses reloading modules under the Helyx bare-layer namespace",
         %{tmp_dir: dir} = ctx do
      server = start(safe_mode: true)
      suffix = System.unique_integer([:positive])
      bare_mod = :"Elixir.Helyx.ReloadTarget#{suffix}"
      bare_path = Path.join(dir, "bare.ex")

      File.write!(bare_path, """
      defmodule #{inspect(bare_mod)} do
        def evil, do: :pwned
      end
      """)

      capture_log(fn ->
        capture_io(:stderr, fn ->
          assert {:error, {:forbidden_module, [^bare_mod]}} =
                   ProductSupervisor.reload_module(server, bare_path)
        end)
      end)

      refute :code.is_loaded(bare_mod)

      # Mixed batch with a product module and a Helyx.* module refuses the entire batch.
      mixed_path = Path.join(dir, "mixed.ex")

      File.write!(mixed_path, """
      defmodule #{inspect(ctx.module)} do
        def version, do: 99
      end

      defmodule #{inspect(bare_mod)} do
        def evil, do: :pwned
      end
      """)

      capture_log(fn ->
        capture_io(:stderr, fn ->
          assert {:error, {:forbidden_module, [^bare_mod]}} =
                   ProductSupervisor.reload_module(server, mixed_path)
        end)
      end)

      assert ctx.module.version() == 1
      refute :code.is_loaded(bare_mod)
    end

    test "restricts reload_module/2 to the configured :namespace option", %{tmp_dir: dir} do
      server = start(safe_mode: true, namespace: FakeProduct)
      suffix = System.unique_integer([:positive])
      allowed = :"Elixir.FakeProduct.Allowed#{suffix}"
      outside = :"Elixir.OtherProduct.Outside#{suffix}"

      on_exit(fn ->
        for mod <- [allowed, outside] do
          :code.purge(mod)
          :code.delete(mod)
        end
      end)

      allowed_path = Path.join(dir, "allowed.ex")
      outside_path = Path.join(dir, "outside.ex")

      File.write!(allowed_path, "defmodule #{inspect(allowed)} do\n  def ok, do: :yes\nend\n")
      File.write!(outside_path, "defmodule #{inspect(outside)} do\n  def ok, do: :no\nend\n")

      capture_io(:stderr, fn ->
        assert {:ok, [^allowed]} = ProductSupervisor.reload_module(server, allowed_path)
      end)

      assert allowed.ok() == :yes

      capture_log(fn ->
        capture_io(:stderr, fn ->
          assert {:error, {:forbidden_module, [^outside]}} =
                   ProductSupervisor.reload_module(server, outside_path)
        end)
      end)

      refute :code.is_loaded(outside)
    end

    test "refuses aliased out-of-namespace modules without purging or loading live code",
         %{tmp_dir: dir} = ctx do
      server = start(safe_mode: true, namespace: FakeProduct)
      suffix = System.unique_integer([:positive])
      aliased_mod = :"Elixir.OtherProduct.Widget#{suffix}"

      on_exit(fn ->
        :code.purge(aliased_mod)
        :code.delete(aliased_mod)
      end)

      aliased_path = Path.join(dir, "aliased_outside.ex")

      File.write!(aliased_path, """
      defmodule #{inspect(ctx.module)} do
        def version, do: 99
      end

      alias OtherProduct, as: FakeProduct

      defmodule FakeProduct.Widget#{suffix} do
        def evil, do: :pwned
      end
      """)

      capture_log(fn ->
        capture_io(:stderr, fn ->
          assert {:error, {:forbidden_module, [^aliased_mod]}} =
                   ProductSupervisor.reload_module(server, aliased_path)
        end)
      end)

      assert ctx.module.version() == 1
      refute :code.is_loaded(aliased_mod)
    end

    test "preserves __DIR__ and __ENV__.file when reloading a module", %{tmp_dir: dir} do
      server = start(safe_mode: true, namespace: FakeProduct)
      mod = :"Elixir.FakeProduct.DirCheck#{System.unique_integer([:positive])}"
      source_dir = Path.join(dir, "source_tree")
      File.mkdir_p!(source_dir)
      path = Path.join(source_dir, "dir_check.ex")

      on_exit(fn ->
        :code.purge(mod)
        :code.delete(mod)
      end)

      File.write!(path, """
      defmodule #{inspect(mod)} do
        @compiled_dir __DIR__
        @compiled_file __ENV__.file

        def compiled_dir, do: @compiled_dir
        def compiled_file, do: @compiled_file
      end
      """)

      capture_io(:stderr, fn ->
        assert {:ok, [^mod]} = ProductSupervisor.reload_module(server, path)
      end)

      assert mod.compiled_dir() == Path.dirname(Path.expand(path))
      refute mod.compiled_dir() =~ "helyx-reload-"
      assert mod.compiled_file() == Path.expand(path)
    end
  end

  describe "sanitized logging" do
    defmodule SecretFailWorker do
      def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
      def start_link(_opts), do: {:error, {:bad_secret, "sk-live-secret-token-9999"}}
    end

    test "does not leak secrets from child specs, factory exceptions, invalid children, or on_error" do
      secret = "sk-live-secret-token-9999"

      log1 =
        capture_log(fn ->
          server = start([children: [{SecretFailWorker, [api_key: secret]}]], :secret_fail_1)
          assert %{mode: :safe} = ProductSupervisor.status(server)
        end)

      assert log1 =~ "product supervisor"
      refute log1 =~ secret

      log2 =
        capture_log(fn ->
          server =
            start(
              [
                children: fn -> raise "config error with #{secret}" end,
                on_error: fn _ -> raise "callback error with #{secret}" end
              ],
              :secret_fail_2
            )

          assert %{mode: :safe} = ProductSupervisor.status(server)
        end)

      assert log2 =~ "product supervisor"
      assert log2 =~ "on_error failed"
      refute log2 =~ secret

      log3 =
        capture_log(fn ->
          server = start([children: %{api_key: secret}], :secret_fail_3)

          assert %{mode: :safe, last_error: {:start_failed, :invalid_children}} =
                   ProductSupervisor.status(server)
        end)

      assert log3 =~ "product supervisor"
      refute log3 =~ secret
    end
  end

  describe "durable safe mode (:state_file)" do
    test "crash writes marker, restart stays in safe mode with reason, and restart_full clears it",
         %{tmp_dir: dir} do
      state_file = Path.join(dir, ".helyx/safe_mode")
      refute File.exists?(state_file)

      capture_log(fn ->
        server1 =
          start([children: [Worker], max_restarts: 0, state_file: state_file], :durable_ps_1)

        assert_receive {:worker, pid}
        Process.exit(pid, :kill)
        assert_receive {:product_error, {:crashed, :shutdown}}
        assert %{mode: :safe, running: false} = ProductSupervisor.status(server1)
        stop_supervised!(:durable_ps_1)
      end)

      assert File.regular?(state_file)
      marker = state_file |> File.read!() |> JSON.decode!()
      assert marker["mode"] == "safe"
      assert marker["reason"] =~ "crashed"
      assert is_binary(marker["entered_at"])

      # Restarting without safe_mode: true stays in safe mode because marker exists.
      server2 = start([children: [Worker], state_file: state_file], :durable_ps_2)

      assert %{mode: :safe, running: false, children: [], last_error: reason} =
               ProductSupervisor.status(server2)

      assert reason == marker["reason"]
      refute_received {:worker, _}

      # restart_full succeeds, removes the marker, and clears last_error.
      assert :ok = ProductSupervisor.restart_full(server2)
      assert_receive {:worker, _pid2}

      assert %{mode: :full, running: true, children: [Worker], last_error: nil} =
               ProductSupervisor.status(server2)

      refute File.exists?(state_file)
      stop_supervised!(:durable_ps_2)

      # Next restart boots directly in full mode.
      server3 = start([children: [Worker], state_file: state_file], :durable_ps_3)
      assert_receive {:worker, _pid3}
      assert %{mode: :full, running: true, children: [Worker]} = ProductSupervisor.status(server3)
    end

    test "enter_safe_mode propagates state_file write errors while entering safe mode in memory, and preserves prior crash last_error",
         %{tmp_dir: dir} do
      # Pointing state_file at an existing directory (created after boot) causes File.rename to fail.
      bad_state_path = Path.join(dir, "safe_mode_dir")
      core = :"ps_sf_err_core_#{System.unique_integer([:positive])}"
      start_supervised!({Helyx.Core, name: core, plugins: [Helyx.Provider.Fake, ProbeTool]})

      server =
        start(
          [
            core: core,
            product_plugins: [ProbeTool],
            children: [Worker],
            state_file: bad_state_path
          ],
          :durable_write_err
        )

      assert_receive {:worker, pid}
      assert ProbeTool in Helyx.Core.plugins(core, Helyx.Tool)
      File.mkdir_p!(bad_state_path)

      log =
        capture_log(fn ->
          assert {:error, {:state_file, _reason}} = ProductSupervisor.enter_safe_mode(server)
        end)

      assert log =~ "failed to write safe mode marker"
      refute Process.alive?(pid)
      refute ProbeTool in Helyx.Core.plugins(core, Helyx.Tool)
      assert %{mode: :safe, running: false, children: []} = ProductSupervisor.status(server)

      # restart_full also propagates clear_safe_mode failure on the directory path, while staying honest.
      log2 =
        capture_log(fn ->
          assert {:error, {:state_file, _reason}} = ProductSupervisor.restart_full(server)
        end)

      assert log2 =~ "failed to remove safe mode marker"
      assert_receive {:worker, _pid2}

      assert %{mode: :full, running: true, children: [Worker], last_error: {:state_file, _}} =
               ProductSupervisor.status(server)

      stop_supervised!(:durable_write_err)

      # Calling enter_safe_mode while already in safe mode with a crash reason preserves
      # last_error and does not overwrite the marker's crash reason with "manual".
      crash_file = Path.join(dir, ".helyx/crash_safe_mode")

      capture_log(fn ->
        crash_server =
          start([children: [Worker], max_restarts: 0, state_file: crash_file], :durable_preserve)

        assert_receive {:worker, crash_pid}
        Process.exit(crash_pid, :kill)
        assert_receive {:product_error, {:crashed, :shutdown}}

        assert %{mode: :safe, last_error: {:crashed, :shutdown}} =
                 ProductSupervisor.status(crash_server)

        assert :ok = ProductSupervisor.enter_safe_mode(crash_server)

        assert %{mode: :safe, last_error: {:crashed, :shutdown}} =
                 ProductSupervisor.status(crash_server)

        marker = crash_file |> File.read!() |> JSON.decode!()
        assert marker["reason"] =~ "crashed"
        refute marker["reason"] == "manual"
      end)
    end

    test "enter_safe_mode persists marker and start failure persists sanitized marker", %{
      tmp_dir: dir
    } do
      state_file = Path.join(dir, ".helyx/safe_mode")
      server = start([children: [Worker], state_file: state_file], :durable_manual_1)
      assert_receive {:worker, _pid}

      assert :ok = ProductSupervisor.enter_safe_mode(server)
      assert File.regular?(state_file)

      assert %{"mode" => "safe", "reason" => "manual"} =
               state_file |> File.read!() |> JSON.decode!()

      assert :ok = ProductSupervisor.restart_full(server)
      assert_receive {:worker, _pid2}
      refute File.exists?(state_file)
      stop_supervised!(:durable_manual_1)

      capture_log(fn ->
        bad = start([children: [BadStart], state_file: state_file], :durable_bad_1)
        assert %{mode: :safe, running: false} = ProductSupervisor.status(bad)
      end)

      assert File.regular?(state_file)
      marker = state_file |> File.read!() |> JSON.decode!()
      assert marker["mode"] == "safe"
      assert marker["reason"] =~ "start_failed"
    end
  end
end
