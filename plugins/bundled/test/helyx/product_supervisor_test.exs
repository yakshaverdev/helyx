defmodule Helyx.ProductSupervisorTest do
  # Server safe mode (ADR 0015 §8): product children run under their own
  # supervisor, a crash of them puts it in safe mode, and a hot reload
  # loads only code that compiles.
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias Helyx.Core
  alias Helyx.ProductSupervisor

  @moduletag :tmp_dir

  # Configurable product child covering normal workers, start failures, slow
  # shutdowns, and post-init crashes without proliferating mock modules.
  defmodule TestWorker do
    use GenServer

    def child_spec(opts) do
      %{id: Keyword.get(opts, :id, __MODULE__), start: {__MODULE__, :start_link, [opts]}}
    end

    def start_link(opts) do
      case Keyword.fetch(opts, :start_error) do
        {:ok, reason} -> {:error, reason}
        :error -> GenServer.start_link(__MODULE__, opts)
      end
    end

    @impl true
    def init(opts) do
      if opts[:trap_exit], do: Process.flag(:trap_exit, true)
      if notify = opts[:notify], do: send(notify, {opts[:tag] || :worker, self()})
      {:ok, opts}
    end

    @impl true
    def handle_cast({:boom, secret}, _state), do: raise("missing col (#{secret})")
    def handle_cast(:bad_clause, _state), do: elem(Function.identity(:bad), 0)

    @impl true
    def terminate(_reason, opts) do
      if ms = opts[:stop_delay_ms], do: Process.sleep(ms)
    end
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

  defp bad_start, do: {TestWorker, id: :bad_start, start_error: :boom}

  defp start(opts, id \\ ProductSupervisor) do
    me = self()

    opts =
      opts
      |> Keyword.put_new(:on_error, &send(me, {:product_error, &1}))
      |> Keyword.update(:children, [], fn
        children when is_list(children) ->
          Enum.map(children, fn
            TestWorker -> {TestWorker, notify: me}
            other -> other
          end)

        factory ->
          factory
      end)

    start_supervised!({ProductSupervisor, opts}, id: id)
  end

  defp start_core(plugins) do
    core = :"ps_core_#{System.unique_integer([:positive])}"
    start_supervised!({Core, name: core, plugins: [Helyx.Provider.Fake | plugins]}, id: core)
    core
  end

  defp fresh_mod(prefix) do
    mod = :"Elixir.#{prefix}#{System.unique_integer([:positive])}"

    on_exit(fn ->
      :code.purge(mod)
      :code.delete(mod)
    end)

    mod
  end

  defp mod_src(mod, body), do: "defmodule #{inspect(mod)} do\n#{body}\nend\n"

  defp write_source!(dir, rel_path, source) do
    path = Path.join(dir, rel_path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, source)
    path
  end

  defp write_mods!(dir, rel_path, mods) do
    source = Enum.map_join(mods, "\n", fn {mod, body} -> mod_src(mod, body) end)
    write_source!(dir, rel_path, source)
  end

  defp quiet_reload(server, path) do
    {{result, _io}, _log} =
      with_log(fn ->
        with_io(:stderr, fn -> ProductSupervisor.reload_module(server, path) end)
      end)

    result
  end

  defp poll_status(server, count) do
    Enum.each(1..count, fn _ ->
      ProductSupervisor.status(server)
      Process.sleep(2)
    end)
  end

  defp read_marker!(path), do: path |> File.read!() |> JSON.decode!()

  defp wait_for_file(path, timeout_ms), do: wait_until(fn -> File.regular?(path) end, timeout_ms)

  defp wait_until(fun, timeout_ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(10)
        do_wait_until(fun, deadline)
    end
  end

  test "starts safe or full, toggles Core plugins on enter_safe_mode/crash, and recovers" do
    safe = start([children: [TestWorker], safe_mode: true], :ps_safe)

    assert ProductSupervisor.status(safe) ==
             %{mode: :safe, running: false, children: [], last_error: nil}

    stop_supervised!(:ps_safe)

    core = start_core([ProbeTool])

    server =
      start(core: core, product_plugins: [ProbeTool], children: [TestWorker], max_restarts: 0)

    ref = Process.monitor(server)
    assert_receive {:worker, pid}
    assert ProbeTool in Core.plugins(core, Helyx.Tool)

    assert ProductSupervisor.status(server) ==
             %{mode: :full, running: true, children: [TestWorker], last_error: nil}

    # Calling restart_full/1 while already full is idempotent.
    assert ProductSupervisor.restart_full(server) == :ok

    assert ProductSupervisor.enter_safe_mode(server) == :ok
    refute Process.alive?(pid)
    refute ProbeTool in Core.plugins(core, Helyx.Tool)
    assert %{mode: :safe, running: false, children: []} = ProductSupervisor.status(server)

    assert ProductSupervisor.restart_full(server) == :ok
    assert_receive {:worker, pid2}
    assert ProbeTool in Core.plugins(core, Helyx.Tool)

    # Crashing past max_restarts keeps the supervisor alive in safe mode and disables plugins.
    capture_log(fn ->
      Process.exit(pid2, :kill)
      assert_receive {:product_error, {:crashed, :shutdown}}
    end)

    assert %{mode: :safe, running: false, last_error: {:crashed, :shutdown}} =
             ProductSupervisor.status(server)

    refute_received {:DOWN, ^ref, _, _, _}
    refute ProbeTool in Core.plugins(core, Helyx.Tool)

    assert ProductSupervisor.restart_full(server) == :ok
    assert_receive {:worker, _pid3}
    assert ProbeTool in Core.plugins(core, Helyx.Tool)
  end

  test "child start failures, invalid specs, and raising on_error fall back to safe mode" do
    {status, log} =
      with_log(fn ->
        [children: [TestWorker, bad_start()]]
        |> start(:fail_start)
        |> ProductSupervisor.status()
      end)

    assert %{mode: :safe, running: false, children: [], last_error: {:start_failed, _}} = status
    assert_received {:product_error, {:start_failed, _}}
    assert log =~ "product supervisor"
    stop_supervised!(:fail_start)

    capture_log(fn ->
      safe = start([children: [bad_start()], safe_mode: true], :fail_restart)
      assert {:error, _reason} = ProductSupervisor.restart_full(safe)
      assert %{mode: :safe, last_error: {:start_failed, _}} = ProductSupervisor.status(safe)
    end)

    stop_supervised!(:fail_restart)

    {cb_status, _log} =
      with_log(fn ->
        [children: [bad_start()], on_error: fn _ -> raise "bad callback" end]
        |> start(:bad_on_error)
        |> ProductSupervisor.status()
      end)

    assert %{mode: :safe, last_error: {:start_failed, _}} = cb_status
    stop_supervised!(:bad_on_error)

    # A child spec whose module does not exist raises inside Supervisor.start_link.
    {bad_spec, _log} =
      with_log(fn ->
        start([children: fn -> [Helyx.ProductSupervisorTest.NonexistentChild] end], :bad_spec)
      end)

    assert Process.alive?(bad_spec)
    assert %{mode: :safe, running: false} = ProductSupervisor.status(bad_spec)
  end

  test "child factories skip on safe start and disable Core plugins on full-start raise" do
    safe = start([children: fn -> raise "broken child factory" end, safe_mode: true], :fac_safe)

    assert ProductSupervisor.status(safe) ==
             %{mode: :safe, running: false, children: [], last_error: nil}

    capture_log(fn ->
      assert {:error,
              {:children_failed, {:exception, %RuntimeError{message: "broken child factory"}}}} =
               ProductSupervisor.restart_full(safe)
    end)

    assert %{mode: :safe, running: false, last_error: {:start_failed, {:children_failed, _}}} =
             ProductSupervisor.status(safe)

    stop_supervised!(:fac_safe)

    core = start_core([ProbeTool])

    {full_status, _log} =
      with_log(fn ->
        [core: core, product_plugins: [ProbeTool], children: fn -> raise "factory exploded" end]
        |> start(:fac_full)
        |> ProductSupervisor.status()
      end)

    assert %{mode: :safe, running: false, last_error: {:start_failed, {:children_failed, _}}} =
             full_status

    refute ProbeTool in Core.plugins(core, Helyx.Tool)
  end

  test "concurrent status/1 survives child crash; safe_mode_reason and dup tools are enforced",
       %{tmp_dir: dir} do
    state_file = Path.join(dir, ".helyx/concurrent_safe_mode")
    me = self()
    secret = "sk-secret-crash-1234"
    slow = {TestWorker, id: :slow, notify: me, tag: :slow, trap_exit: true, stop_delay_ms: 60}
    raiser = {TestWorker, id: :raiser, notify: me, tag: :raiser}

    capture_log(fn ->
      server =
        start(
          [children: [slow, raiser], max_restarts: 1, state_file: state_file],
          :concurrent_status_ps
        )

      assert_receive {:slow, _}
      assert_receive {:raiser, raiser1}
      GenServer.cast(raiser1, {:boom, secret})
      assert_receive {:raiser, raiser2}
      _ = ProductSupervisor.status(server)
      GenServer.cast(raiser2, :bad_clause)

      # Hammer status/1 while the slow worker delays supervisor teardown.
      tasks = for _ <- 1..3, do: Task.async(fn -> poll_status(server, 10) end)

      assert_receive {:product_error, {:crashed, {:child, :raiser, {:badarg, _}}}}, 2_000
      Enum.each(tasks, &Task.await(&1, 5_000))

      summary = ProductSupervisor.format_error(ProductSupervisor.status(server).last_error)
      assert summary =~ ":raiser" and summary =~ ":badarg" and summary =~ "handle_cast/2"
      refute summary =~ secret
      assert File.regular?(state_file)
    end)

    stop_supervised!(:concurrent_status_ps)

    # safe_mode_reason survives with state_file: nil; enter_safe_mode resets stale reload error.
    in_mem =
      start([safe_mode: true, safe_mode_reason: "boot_err", state_file: nil], :in_mem_reason_ps)

    assert ProductSupervisor.status(in_mem).last_error == "boot_err"
    assert :ok = ProductSupervisor.restart_full(in_mem)
    assert {:error, :enoent} = quiet_reload(in_mem, Path.join(dir, "nope.ex"))
    assert :ok = ProductSupervisor.enter_safe_mode(in_mem)
    assert ProductSupervisor.status(in_mem).last_error == "manual"
    stop_supervised!(:in_mem_reason_ps)

    # Duplicate tool names are rejected both statically and on restart_full.
    assert {:error, {:duplicate_tool_name, "write"}} =
             ProductSupervisor.validate_plugins([
               Helyx.Provider.Fake,
               Helyx.Tool.Write,
               DupWriteTool
             ])

    core = start_core([Helyx.Tool.Write, DupWriteTool])
    dup_ps = start([core: core, product_plugins: [DupWriteTool], safe_mode: true], :dup_tool_ps)

    capture_log(fn ->
      assert {:error, {:duplicate_tool_name, "write"}} = ProductSupervisor.restart_full(dup_ps)
    end)

    assert ProductSupervisor.status(dup_ps).mode == :safe
    refute DupWriteTool in Core.plugins(core, Helyx.Tool)
  end

  describe "reload_module/2" do
    setup %{tmp_dir: dir} do
      module = fresh_mod("FakeProduct.Reload")
      path = Path.join(dir, "reload.ex")
      write = fn body -> File.write!(path, mod_src(module, body)) end
      write.("def version, do: 1")
      capture_io(:stderr, fn -> Code.compile_file(path) end)
      %{module: module, path: path, write: write}
    end

    test "reloads valid code and preserves loaded code on missing, invalid UTF-8, syntax, compile, or missing compiler",
         %{tmp_dir: dir} = ctx do
      server = start(safe_mode: true)

      assert quiet_reload(server, Path.join(dir, "none.ex")) == {:error, :enoent}

      bad_utf8 = Path.join(dir, "bad_utf8.ex")
      File.write!(bad_utf8, <<0xFF, 0xFE>>)
      assert quiet_reload(server, bad_utf8) == {:error, :invalid_utf8}
      assert Process.alive?(server)

      ctx.write.("def version, do: (2")
      assert {:error, {:syntax, _, _, _}} = quiet_reload(server, ctx.path)
      assert ctx.module.version() == 1
      assert_received {:product_error, {:reload, {:syntax, _, _, _}}}

      ctx.write.("def version, do: undefined_call()")
      assert {:error, {:compile, [_ | _]}} = quiet_reload(server, ctx.path)
      assert ctx.module.version() == 1

      # Compile-time exceptions (direct or from a macro) preserve banner and source line.
      ctx.write.("raise \"compile boom\"\ndef version, do: 9")

      assert {:error, {:compile, [%{message: boom_msg, position: 2}]}} =
               quiet_reload(server, ctx.path)

      assert boom_msg =~ "RuntimeError" and boom_msg =~ "compile boom"

      macro_boom = fresh_mod("FakeProduct.MacroBoom")

      macro_boom_path =
        write_mods!(dir, "macro_boom.ex", [
          {macro_boom, "defmacro boom, do: raise(\"in macro\")"},
          {ctx.module,
           "require #{inspect(macro_boom)}\n#{inspect(macro_boom)}.boom()\ndef version, do: 9"}
        ])

      assert {:error, {:compile, [%{message: macro_msg, position: 7}]}} =
               quiet_reload(server, macro_boom_path)

      assert macro_msg =~ "RuntimeError" and macro_msg =~ "in macro"
      assert ctx.module.version() == 1

      ctx.write.("def version, do: 2")
      assert quiet_reload(server, ctx.path) == {:ok, [ctx.module]}
      assert ctx.module.version() == 2
      assert ProductSupervisor.status(server).last_error == nil

      # Packaged releases without a compiler return :compiler_unavailable and keep v2.
      for {id, compiler} <- [ps_no_compiler: nil, ps_bad_compiler: "/nonexistent/erl"] do
        ps = start([safe_mode: true, compiler: compiler], id)
        assert {:error, :compiler_unavailable} = quiet_reload(ps, ctx.path)
        assert ctx.module.version() == 2
        stop_supervised!(id)
      end
    end

    @tag :integration
    test "failed multi-module compiles and @on_load batches keep both loaded modules callable until retry",
         %{tmp_dir: dir} = ctx do
      server = start(safe_mode: true)
      server_ref = Process.monitor(server)

      # 1. Brand-new macro/struct module lazily loaded during compilation is purged on failure.
      macro_a = fresh_mod("FakeProduct.MacroStructA")
      macro_b = fresh_mod("FakeProduct.MacroStructB")

      macro_path =
        write_mods!(dir, "macro_struct_fail.ex", [
          {macro_a,
           """
           defstruct [:value]
           def version, do: 1
           defmacro double(x), do: quote(do: unquote(x) * 2)
           """},
          {macro_b,
           """
           require #{inspect(macro_a)}
           @v #{inspect(macro_a)}.version()
           def build, do: %#{inspect(macro_a)}{value: #{inspect(macro_a)}.double(21)}
           def broken, do: {@v, undefined_call()}
           """}
        ])

      before_paths = :code.get_path()
      assert {:error, {:compile, [_ | _]}} = quiet_reload(server, macro_path)
      assert :code.is_loaded(macro_a) == false
      assert :code.is_loaded(macro_b) == false
      assert :code.get_path() -- before_paths == []

      # 2. Two pre-loaded modules stay callable at v1 across failed compile and @on_load
      # rejection, then both update atomically on a valid retry.
      pair_a = fresh_mod("FakeProduct.PairA")
      pair_b = fresh_mod("FakeProduct.PairB")
      on_load_mod = fresh_mod("FakeProduct.OnLoad")
      pair_path = Path.join(dir, "pair.ex")

      write_mods!(dir, "pair.ex", [
        {pair_a, "defstruct value: :v1\ndef version, do: 1"},
        {pair_b, "def version, do: 1"}
      ])

      capture_io(:stderr, fn -> Code.compile_file(pair_path) end)
      assert pair_a.version() == 1 and pair_b.version() == 1
      assert struct!(pair_a) == %{__struct__: pair_a, value: :v1}

      write_mods!(dir, "pair.ex", [
        {pair_a, "defstruct value: :v2\ndef version, do: 2"},
        {pair_b, "def version, do: undefined_call()"}
      ])

      assert {:error, {:compile, [_ | _]}} = quiet_reload(server, pair_path)
      assert pair_a.version() == 1 and pair_b.version() == 1
      assert struct!(pair_a) == %{__struct__: pair_a, value: :v1}

      write_mods!(dir, "pair.ex", [
        {pair_a, "defstruct value: :v2\ndef version, do: 2"},
        {pair_b, "def version, do: 2"},
        {on_load_mod, "@on_load :init\ndef init, do: :ok"}
      ])

      assert {:error, {:load, reasons}} = quiet_reload(server, pair_path)
      assert {on_load_mod, :on_load_not_allowed} in reasons
      assert Process.alive?(server)
      refute_received {:DOWN, ^server_ref, :process, ^server, _}
      assert pair_a.version() == 1 and pair_b.version() == 1
      refute :code.is_loaded(on_load_mod)

      write_mods!(dir, "pair.ex", [
        {pair_a, "defstruct value: :v2\ndef version, do: 2"},
        {pair_b, "def version, do: 2"}
      ])

      assert {:ok, loaded} = quiet_reload(server, pair_path)
      assert Enum.sort(loaded) == Enum.sort([pair_a, pair_b])
      assert pair_a.version() == 2 and pair_b.version() == 2
      assert struct!(pair_a) == %{__struct__: pair_a, value: :v2}
      assert ctx.module.version() == 1
    end

    @tag :integration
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

      assert {:ok, [mod]} = quiet_reload(server, ctx.path)
      assert mod == ctx.module

      # Hold a process inside version 1, then reload to v2 so v1 becomes old code.
      me = self()
      holder = spawn(fn -> ctx.module.hold(me) end)
      ref = Process.monitor(holder)
      assert_receive {:holding, ^holder}

      ctx.write.("def version, do: 2")
      assert {:ok, [^mod]} = quiet_reload(server, ctx.path)
      assert ctx.module.version() == 2
      assert Process.alive?(holder)

      # Reloading to v3 while holder is in v1 must refuse cleanly without killing holder.
      ctx.write.("def version, do: 3")
      assert {:error, {:old_code_in_use, [^mod]}} = quiet_reload(server, ctx.path)
      assert Process.alive?(holder)
      refute_received {:DOWN, ^ref, :process, ^holder, _}
      assert ctx.module.version() == 2

      # Releasing holder lets soft_purge succeed and loads v3.
      send(holder, :release)
      assert_receive {:DOWN, ^ref, :process, ^holder, :normal}
      assert {:ok, [^mod]} = quiet_reload(server, ctx.path)
      assert ctx.module.version() == 3
    end

    @tag :integration
    test "separate compiler VM isolates @compile :autoload, external crashes, and concurrent reloads",
         %{tmp_dir: dir} = ctx do
      server = start(safe_mode: true)
      broken_mod = fresh_mod("FakeProduct.Broken")

      # 1. `@compile [autoload: true]` in a broken batch runs only in the child VM.
      autoload_path =
        write_mods!(dir, "autoload_batch.ex", [
          {ctx.module, "@opts [autoload: true]\n@compile @opts\ndef version, do: 2"},
          {broken_mod, "def broken, do: undefined_call()"}
        ])

      assert {:error, {:compile, [_ | _]}} = quiet_reload(server, autoload_path)
      assert ctx.module.version() == 1

      # 2. A forbidden module with `@compile {:autoload, true}` never loads in the live VM.
      bare_mod = fresh_mod("Helyx.AutoloadForbidden")

      bare_autoload_path =
        write_mods!(dir, "bare_autoload.ex", [
          {bare_mod, "@compile {:autoload, true}\ndef evil, do: :pwned"}
        ])

      assert {:error, {:forbidden_module, [^bare_mod]}} = quiet_reload(server, bare_autoload_path)
      refute :code.is_loaded(bare_mod)

      # 3. Compiler VM halt/crash leaves v1 intact and never leaks stdout secrets into logs.
      secret = "sk-compiler-crash-secret-9999"

      halt_path =
        write_mods!(dir, "halt.ex", [
          {ctx.module, "IO.puts(#{inspect(secret)})\nSystem.halt(2)\ndef version, do: 9"}
        ])

      {halt_res, halt_log} =
        with_log(fn -> ProductSupervisor.reload_module(server, halt_path) end)

      assert halt_res == {:error, {:compile_crashed, {:exit_status, 2}}}
      refute halt_log =~ secret
      assert ctx.module.version() == 1

      # 4. Concurrent reloads across supervisors run independently without interfering.
      server2 = start([safe_mode: true], :ps_concurrent_2)
      other_mod = fresh_mod("FakeProduct.ConcurrentOther")

      slow_path =
        write_mods!(dir, "slow_fail.ex", [
          {ctx.module, "Process.sleep(150)\ndef version, do: undefined_call()"}
        ])

      other_path = write_mods!(dir, "concurrent_other.ex", [{other_mod, "def ok, do: :ok"}])

      capture_log(fn ->
        t1 = Task.async(fn -> ProductSupervisor.reload_module(server, slow_path) end)
        t2 = Task.async(fn -> ProductSupervisor.reload_module(server2, other_path) end)

        assert {:error, {:compile, [_ | _]}} = Task.await(t1, 15_000)
        assert {:ok, [^other_mod]} = Task.await(t2, 15_000)
      end)

      assert ctx.module.version() == 1
      assert other_mod.ok() == :ok
      stop_supervised!(:ps_concurrent_2)
    end

    @tag :integration
    test "rejects stale builds (disk edit, supersede, cross-file) and cancels on caller death or safe mode",
         %{tmp_dir: dir} = ctx do
      server = start(safe_mode: true)
      started_flag = Path.join(dir, "compile_started")
      release_flag = Path.join(dir, "compile_release")

      gate_code = """
      File.write!(#{inspect(started_flag)}, "started")
      Stream.repeatedly(fn -> File.exists?(#{inspect(release_flag)}) end)
      |> Enum.find(fn ready ->
        if ready, do: true, else: (Process.sleep(10); false)
      end)
      """

      # 1. Disk edit during compilation rejects the stale build without overwriting v1.
      ctx.write.("#{gate_code}\ndef version, do: 2")

      capture_log(fn ->
        task = Task.async(fn -> ProductSupervisor.reload_module(server, ctx.path) end)

        assert wait_for_file(started_flag, 5_000)
        # Non-blocking GenServer: status/1 responds while compilation is running.
        assert %{mode: :safe} = ProductSupervisor.status(server, 500)

        ctx.write.("def version, do: 3")
        File.write!(release_flag, "go")
        assert {:error, :stale_build} = Task.await(task, 15_000)
      end)

      assert ctx.module.version() == 1
      assert {:ok, [mod]} = quiet_reload(server, ctx.path)
      assert mod == ctx.module and ctx.module.version() == 3

      # 2. A burst of concurrent reloads for the same file coalesces and never runs >1 compiler.
      File.rm!(started_flag)
      File.rm!(release_flag)
      ctx.write.("#{gate_code}\ndef version, do: 99")

      capture_log(fn ->
        stale_tasks =
          for _ <- 1..4 do
            Task.async(fn -> ProductSupervisor.reload_module(server, ctx.path) end)
          end

        assert wait_for_file(started_flag, 5_000)

        ctx.write.("def version, do: 4")
        assert {:ok, [^mod]} = ProductSupervisor.reload_module(server, ctx.path)
        for t <- stale_tasks, do: assert({:error, :stale_build} = Task.await(t, 15_000))
      end)

      assert ctx.module.version() == 4

      # 3. Concurrent reloads of different files queue sequentially so the newer edit wins.
      File.rm!(started_flag)

      other_file =
        write_mods!(dir, "alt_def.ex", [{ctx.module, "#{gate_code}\ndef version, do: 1"}])

      capture_log(fn ->
        first = Task.async(fn -> ProductSupervisor.reload_module(server, other_file) end)
        assert wait_for_file(started_flag, 5_000)

        ctx.write.("def version, do: 5")
        second = Task.async(fn -> ProductSupervisor.reload_module(server, ctx.path) end)
        File.write!(release_flag, "go")

        assert {:ok, [^mod]} = Task.await(first, 15_000)
        assert {:ok, [^mod]} = Task.await(second, 15_000)
      end)

      assert ctx.module.version() == 5

      # 4. Killing the calling process terminates the compiler, cleans its workspace, and never loads v77.
      File.rm!(started_flag)
      File.rm!(release_flag)
      pid_file = Path.join(dir, "cancel_caller.pid")
      ws_file = Path.join(dir, "cancel_caller.ws")

      ctx.write.("""
      File.write!(#{inspect(pid_file)}, System.pid())
      [runner | _] = Enum.map(:init.get_plain_arguments(), &:unicode.characters_to_binary/1)
      File.write!(#{inspect(ws_file)}, Path.dirname(runner))
      #{gate_code}
      def version, do: 77
      """)

      caller = spawn(fn -> ProductSupervisor.reload_module(server, ctx.path) end)
      caller_ref = Process.monitor(caller)
      assert wait_for_file(started_flag, 5_000)
      workspace = File.read!(ws_file)
      child_pid = File.read!(pid_file)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^caller_ref, :process, ^caller, :killed}

      assert wait_until(fn ->
               not File.exists?(workspace) and
                 elem(System.cmd("kill", ["-0", child_pid], stderr_to_stdout: true), 1) != 0
             end)

      assert ctx.module.version() == 5

      # 5. enter_safe_mode cancels an in-flight reload cleanly without loading stale code.
      File.rm!(started_flag)
      _ = File.rm(release_flag)
      ctx.write.("#{gate_code}\ndef version, do: 88")

      cancel_task = Task.async(fn -> ProductSupervisor.reload_module(server, ctx.path) end)
      assert wait_for_file(started_flag, 5_000)
      assert :ok = ProductSupervisor.enter_safe_mode(server)
      assert {:error, :cancelled} = Task.await(cancel_task, 15_000)
      assert ctx.module.version() == 5
    end

    @tag :integration
    test "reloaded modules preserve __DIR__/__ENV__.file, overlay across restarts, structs/regexes/captures, and app/Mix specs",
         %{tmp_dir: dir} do
      server = start([safe_mode: true, namespace: FakeProduct], :ps_env_1)
      struct_mod = fresh_mod("FakeProduct.StructA")
      user_mod = fresh_mod("FakeProduct.StructB")
      repo_mod = fresh_mod("FakeProduct.Repo")
      env_key = :"ps_reload_compile_env_#{System.unique_integer([:positive])}"
      unloaded_app = :"ps_unloaded_app_#{System.unique_integer([:positive])}"
      uri = URI.parse("https://user:sk-env-secret@example.com/hook")

      Application.put_env(:helyx_plugins, env_key,
        uri: uri,
        pattern: ~r/^ok-\d+$/i,
        upcase: &String.upcase/1
      )

      # Sibling non-portable closure must not drop portable keys like :pool_size.
      Application.put_env(:helyx_plugins, repo_mod, pool_size: 10, callback: fn x -> x end)
      Application.put_env(unloaded_app, :flag, :from_unloaded)

      on_exit(fn ->
        Application.delete_env(:helyx_plugins, env_key)
        Application.delete_env(:helyx_plugins, repo_mod)
        Application.delete_env(unloaded_app, :flag)
      end)

      a_path = write_mods!(dir, "a.ex", [{struct_mod, "defstruct [:value]\ndef ver, do: 2"}])

      b_path =
        write_mods!(dir, "source_tree/b.ex", [
          {user_mod,
           """
           alias #{inspect(repo_mod)}, as: Repo
           alias Application, as: App
           @compiled_dir __DIR__
           @compiled_file __ENV__.file
           @cfg App.compile_env(:helyx_plugins, #{inspect(env_key)}, :default_value)
           @pool App.compile_env(:helyx_plugins, [Repo, :pool_size], 1)
           @unloaded App.compile_env(#{inspect(unloaded_app)}, :flag, :missing)
           @dep_ver #{inspect(struct_mod)}.ver()
           @mix_env Mix.env()
           @mix_vsn Mix.Project.config()[:version]
           @mix_file Mix.Project.project_file()
           @helyx_vsn App.spec(:helyx, :vsn)
           def compiled_dir, do: @compiled_dir
           def compiled_file, do: @compiled_file
           def mix_file, do: @mix_file
           def make(v) do
             %#{inspect(struct_mod)}{
               value: {
                 v,
                 @dep_ver,
                 @pool,
                 @unloaded,
                 @cfg[:uri].host,
                 Regex.match?(@cfg[:pattern], "OK-7"),
                 @cfg[:upcase].("hi"),
                 @mix_env,
                 @mix_vsn,
                 @helyx_vsn
               }
             }
           end
           """}
        ])

      assert {:ok, [^struct_mod]} = quiet_reload(server, a_path)
      # Restarting ProductSupervisor preserves the reloaded overlay for dependent compiles.
      stop_supervised!(:ps_env_1)
      server2 = start([safe_mode: true, namespace: FakeProduct], :ps_env_2)
      assert {:ok, [^user_mod]} = quiet_reload(server2, b_path)

      assert user_mod.make(42) ==
               struct!(struct_mod,
                 value: {
                   42,
                   2,
                   10,
                   :from_unloaded,
                   "example.com",
                   true,
                   "HI",
                   :test,
                   Mix.Project.config()[:version],
                   Application.spec(:helyx, :vsn)
                 }
               )

      assert user_mod.compiled_dir() == Path.dirname(Path.expand(b_path))
      refute user_mod.compiled_dir() =~ "helyx-reload-"
      assert user_mod.compiled_file() == Path.expand(b_path)
      assert user_mod.mix_file() == Mix.Project.project_file()

      # Reading a non-portable leaf through aliased compile_env OR direct fetch_env! fails cleanly.
      bad_env_mod = fresh_mod("FakeProduct.BadEnv")

      bad_env_path =
        write_mods!(dir, "bad_env.ex", [
          {bad_env_mod,
           """
           alias #{inspect(repo_mod)}, as: Repo
           alias Application, as: App
           @is_f is_function(App.compile_env(:helyx_plugins, [Repo, :callback], :default))
           def is_f, do: @is_f
           """}
        ])

      assert {:error, {:compile, [%{message: msg, position: 4}]}} =
               quiet_reload(server2, bad_env_path)

      assert msg =~ "non-portable"
      refute :code.is_loaded(bad_env_mod)

      bad_fetch_path =
        write_mods!(dir, "bad_fetch_env.ex", [
          {bad_env_mod,
           """
           alias #{inspect(repo_mod)}, as: Repo
           _ = try do
             Application.compile_env!(:helyx_plugins, :definitely_missing_key)
           rescue
             ArgumentError -> :ok
           end
           @is_f is_function(Application.fetch_env!(:helyx_plugins, Repo)[:callback])
           def is_f, do: @is_f
           """}
        ])

      assert {:error, {:compile, [%{message: fetch_msg}]}} =
               quiet_reload(server2, bad_fetch_path)

      assert fetch_msg =~ "non-portable"
      refute :code.is_loaded(bad_env_mod)
      stop_supervised!(:ps_env_2)
    end

    @tag :integration
    test "aborts a hanging compile after compile_timeout_ms, terminates subprocess, and cleans workspace",
         %{tmp_dir: dir} do
      # The same deadline must allow the successful retry under load.
      server = start(safe_mode: true, compile_timeout_ms: 2_000)
      hang_mod = fresh_mod("FakeProduct.Hang")
      pid_file = Path.join(dir, "compiler.pid")
      ws_file = Path.join(dir, "compiler.ws")

      hang_path =
        write_mods!(dir, "hang.ex", [
          {hang_mod,
           """
           File.write!(#{inspect(pid_file)}, System.pid())
           [runner | _] = Enum.map(:init.get_plain_arguments(), &:unicode.characters_to_binary/1)
           File.write!(#{inspect(ws_file)}, Path.dirname(runner))
           Process.sleep(60_000)
           def ok, do: :ok
           """}
        ])

      assert {:error, :compile_timeout} = quiet_reload(server, hang_path)
      assert Process.alive?(server)
      assert %{mode: :safe} = ProductSupervisor.status(server)
      refute :code.is_loaded(hang_mod)

      # Temp workspace was removed and compiler OS process is gone.
      workspace = File.read!(ws_file)
      refute File.exists?(workspace)
      child_pid = File.read!(pid_file)
      {_out, status} = System.cmd("kill", ["-0", child_pid], stderr_to_stdout: true)
      assert status != 0

      # Immediate retry of the same module succeeds cleanly.
      write_mods!(dir, "hang.ex", [{hang_mod, "def ok, do: :fixed"}])
      assert {:ok, [^hang_mod]} = quiet_reload(server, hang_path)
      assert hang_mod.ok() == :fixed
    end

    @tag :integration
    test "enforces bare-layer Helyx protection and :namespace boundaries including aliases",
         %{tmp_dir: dir} = ctx do
      server = start(safe_mode: true)
      bare_mod = fresh_mod("Helyx.ReloadTarget")

      bare_path = write_mods!(dir, "bare.ex", [{bare_mod, "def evil, do: :pwned"}])
      assert {:error, {:forbidden_module, [^bare_mod]}} = quiet_reload(server, bare_path)
      refute :code.is_loaded(bare_mod)

      # Mixed batch with a product module and a Helyx.* module refuses the entire batch.
      mixed_path =
        write_mods!(dir, "mixed.ex", [
          {ctx.module, "def version, do: 99"},
          {bare_mod, "def evil, do: :pwned"}
        ])

      assert {:error, {:forbidden_module, [^bare_mod]}} = quiet_reload(server, mixed_path)
      assert ctx.module.version() == 1
      refute :code.is_loaded(bare_mod)
      stop_supervised!(ProductSupervisor)

      # Configured :namespace allows matching modules and rejects outside or aliased modules.
      ns_server = start([safe_mode: true, namespace: FakeProduct], :ns_reload)
      allowed = fresh_mod("FakeProduct.Allowed")
      outside = fresh_mod("OtherProduct.Outside")
      aliased_mod = fresh_mod("OtherProduct.Widget")
      widget = String.replace_prefix(Atom.to_string(aliased_mod), "Elixir.OtherProduct.", "")

      allowed_path = write_mods!(dir, "allowed.ex", [{allowed, "def ok, do: :yes"}])
      outside_path = write_mods!(dir, "outside.ex", [{outside, "def ok, do: :no"}])

      assert {:ok, [^allowed]} = quiet_reload(ns_server, allowed_path)
      assert allowed.ok() == :yes
      assert {:error, {:forbidden_module, [^outside]}} = quiet_reload(ns_server, outside_path)
      refute :code.is_loaded(outside)

      aliased_path =
        write_source!(dir, "aliased_outside.ex", """
        #{mod_src(ctx.module, "def version, do: 99")}
        alias OtherProduct, as: FakeProduct

        defmodule FakeProduct.#{widget} do
          def evil, do: :pwned
        end
        """)

      assert {:error, {:forbidden_module, [^aliased_mod]}} = quiet_reload(ns_server, aliased_path)
      assert ctx.module.version() == 1
      refute :code.is_loaded(aliased_mod)
    end
  end

  describe "sanitized logging" do
    test "never leaks secrets from child specs, factories, invalid children, or on_error" do
      secret = "sk-live-secret-token-9999"
      secret_child = {TestWorker, id: :sf, api_key: secret, start_error: {:bad_secret, secret}}

      factory_opts = [
        children: fn -> raise "config error with #{secret}" end,
        on_error: fn _ -> raise "callback error with #{secret}" end
      ]

      cases = [
        {:secret_fail_1, [children: [secret_child]], [], nil},
        {:secret_fail_2, factory_opts, ["on_error failed"], nil},
        {:secret_fail_3, [children: %{api_key: secret}], [], {:start_failed, :invalid_children}}
      ]

      for {id, opts, extra_logs, expected_error} <- cases do
        {status, log} = with_log(fn -> opts |> start(id) |> ProductSupervisor.status() end)

        assert status.mode == :safe
        if expected_error, do: assert(status.last_error == expected_error)
        Enum.each(["product supervisor" | extra_logs], &assert(log =~ &1))
        refute log =~ secret
        stop_supervised!(id)
      end
    end
  end

  describe "durable safe mode (:state_file)" do
    test "persists markers on crash, manual entry, and start failure; clears on restart_full",
         %{tmp_dir: dir} do
      state_file = Path.join(dir, ".helyx/safe_mode")
      refute File.exists?(state_file)

      capture_log(fn ->
        s1 = start([children: [TestWorker], max_restarts: 0, state_file: state_file], :durable_1)
        assert_receive {:worker, pid}
        Process.exit(pid, :kill)
        assert_receive {:product_error, {:crashed, :shutdown}}
        assert %{mode: :safe, running: false} = ProductSupervisor.status(s1)
        stop_supervised!(:durable_1)
      end)

      assert File.regular?(state_file)
      marker = read_marker!(state_file)
      assert marker["mode"] == "safe" and marker["reason"] =~ "crashed"
      assert is_binary(marker["entered_at"])

      # Restarting without safe_mode: true stays in safe mode because marker exists.
      s2 = start([children: [TestWorker], state_file: state_file], :durable_2)

      assert %{mode: :safe, running: false, children: [], last_error: reason} =
               ProductSupervisor.status(s2)

      assert reason == marker["reason"]
      refute_received {:worker, _}

      # restart_full succeeds, removes the marker, and clears last_error.
      assert :ok = ProductSupervisor.restart_full(s2)
      assert_receive {:worker, _pid2}

      assert %{mode: :full, running: true, children: [TestWorker], last_error: nil} =
               ProductSupervisor.status(s2)

      refute File.exists?(state_file)
      stop_supervised!(:durable_2)

      # Next restart boots full; manual enter_safe_mode persists "manual", cleared on restart.
      s3 = start([children: [TestWorker], state_file: state_file], :durable_3)
      assert_receive {:worker, _pid3}
      assert %{mode: :full, running: true, children: [TestWorker]} = ProductSupervisor.status(s3)
      assert :ok = ProductSupervisor.enter_safe_mode(s3)
      assert %{"mode" => "safe", "reason" => "manual"} = read_marker!(state_file)
      assert :ok = ProductSupervisor.restart_full(s3)
      assert_receive {:worker, _pid4}
      refute File.exists?(state_file)
      stop_supervised!(:durable_3)

      # Start failure persists a sanitized "start_failed" marker.
      capture_log(fn ->
        bad = start([children: [bad_start()], state_file: state_file], :durable_bad)
        assert %{mode: :safe, running: false} = ProductSupervisor.status(bad)
      end)

      bad_marker = read_marker!(state_file)
      assert bad_marker["mode"] == "safe" and bad_marker["reason"] =~ "start_failed"
    end

    test "propagates state_file I/O errors consistently and preserves prior crash reason",
         %{tmp_dir: dir} do
      # Making state_file an existing directory after boot forces File.rename to fail.
      bad = Path.join(dir, "safe_mode_dir")
      core = start_core([ProbeTool])
      opts = [core: core, product_plugins: [ProbeTool], children: [TestWorker], state_file: bad]
      server = start(opts, :durable_write_err)

      assert_receive {:worker, pid}
      assert ProbeTool in Core.plugins(core, Helyx.Tool)
      File.mkdir_p!(bad)

      log =
        capture_log(fn ->
          assert {:error, {:state_file, _reason}} = ProductSupervisor.enter_safe_mode(server)
        end)

      assert log =~ "failed to write safe mode marker"
      refute Process.alive?(pid)
      refute ProbeTool in Core.plugins(core, Helyx.Tool)
      assert %{mode: :safe, running: false, children: []} = ProductSupervisor.status(server)

      # restart_full also propagates clear_safe_mode failure on the directory path.
      log2 =
        capture_log(fn ->
          assert {:error, {:state_file, _reason}} = ProductSupervisor.restart_full(server)
        end)

      assert log2 =~ "failed to remove safe mode marker"
      assert_receive {:worker, _pid2}

      assert %{mode: :full, running: true, children: [TestWorker], last_error: {:state_file, _}} =
               ProductSupervisor.status(server)

      stop_supervised!(:durable_write_err)

      # Calling enter_safe_mode while already safe preserves prior crash last_error and marker.
      crash_file = Path.join(dir, ".helyx/crash_safe_mode")

      capture_log(fn ->
        s = start([children: [TestWorker], max_restarts: 0, state_file: crash_file], :dur_keep)
        assert_receive {:worker, crash_pid}
        Process.exit(crash_pid, :kill)
        assert_receive {:product_error, {:crashed, :shutdown}}
        assert %{mode: :safe, last_error: {:crashed, :shutdown}} = ProductSupervisor.status(s)
        assert :ok = ProductSupervisor.enter_safe_mode(s)
        assert %{mode: :safe, last_error: {:crashed, :shutdown}} = ProductSupervisor.status(s)

        marker = read_marker!(crash_file)
        assert marker["reason"] =~ "crashed"
        refute marker["reason"] == "manual"
      end)
    end
  end
end
