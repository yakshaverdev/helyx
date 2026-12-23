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

    test "reloads valid code and preserves loaded code on missing, syntax, or compile errors",
         %{tmp_dir: dir} = ctx do
      server = start(safe_mode: true)

      assert quiet_reload(server, Path.join(dir, "none.ex")) == {:error, :enoent}

      ctx.write.("def version, do: (2")
      assert {:error, {:syntax, _, _, _}} = quiet_reload(server, ctx.path)
      assert ctx.module.version() == 1
      assert_received {:product_error, {:reload, {:syntax, _, _, _}}}

      ctx.write.("def version, do: undefined_call()")
      assert {:error, {:compile, [_ | _]}} = quiet_reload(server, ctx.path)
      assert ctx.module.version() == 1

      ctx.write.("def version, do: 2")
      assert quiet_reload(server, ctx.path) == {:ok, [ctx.module]}
      assert ctx.module.version() == 2
      assert ProductSupervisor.status(server).last_error == nil
    end

    test "failed multi-module compiles and @on_load batches never leak or overwrite loaded code",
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

      # 2. Pre-loaded struct module keeps v1 while new siblings in a failed batch are purged.
      struct_mod = fresh_mod("FakeProduct.ExistingStruct")
      user_mod = fresh_mod("FakeProduct.StructUser")
      broken_mod = fresh_mod("FakeProduct.StructBroken")

      v1_path =
        write_mods!(dir, "struct_v1.ex", [
          {struct_mod, "defstruct value: :v1\ndef version, do: 1"}
        ])

      capture_io(:stderr, fn -> Code.compile_file(v1_path) end)
      assert struct!(struct_mod) == %{__struct__: struct_mod, value: :v1}

      v2_fail_path =
        write_mods!(dir, "struct_v2_fail.ex", [
          {struct_mod, "defstruct value: :v2\ndef version, do: 2"},
          {user_mod,
           """
           @v #{inspect(struct_mod)}.version()
           def build, do: {%#{inspect(struct_mod)}{}, @v}
           defmacro tag, do: :from_user
           """},
          {broken_mod,
           """
           require #{inspect(user_mod)}
           @t #{inspect(user_mod)}.tag()
           def broken, do: {@t, undefined_call()}
           """}
        ])

      assert {:error, {:compile, [_ | _]}} = quiet_reload(server, v2_fail_path)
      assert :code.is_loaded(struct_mod) != false
      assert struct_mod.version() == 1
      assert struct!(struct_mod) == %{__struct__: struct_mod, value: :v1}
      assert :code.is_loaded(user_mod) == false
      assert :code.is_loaded(broken_mod) == false

      # 3. Atomic load rejects a batch with @on_load without partial load or supervisor crash.
      on_load_mod = fresh_mod("FakeProduct.OnLoad")

      on_load_path =
        write_mods!(dir, "batch.ex", [
          {ctx.module, "def version, do: 2"},
          {on_load_mod, "@on_load :init\ndef init, do: :ok"}
        ])

      assert {:error, {:load, reasons}} = quiet_reload(server, on_load_path)
      assert {on_load_mod, :on_load_not_allowed} in reasons
      assert Process.alive?(server)
      refute_received {:DOWN, ^server_ref, :process, ^server, _}
      assert ctx.module.version() == 1
      refute :code.is_loaded(on_load_mod)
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

    test "CompileGuard blocks autoload attributes, @before_compile, and concurrent races",
         %{tmp_dir: dir} = ctx do
      server = start(safe_mode: true)
      broken_mod = fresh_mod("FakeProduct.Broken")

      autoload_path =
        write_mods!(dir, "autoload_batch.ex", [
          {ctx.module, "@opts [autoload: true]\n@compile @opts\ndef version, do: 2"},
          {broken_mod, "def broken, do: undefined_call()"}
        ])

      assert {:error, {:compile, [_ | _]}} = quiet_reload(server, autoload_path)
      assert ctx.module.version() == 1

      # A trailing @before_compile callback injecting {:autoload, true} is also blocked.
      inj_mod = fresh_mod("FakeProduct.BeforeInj")

      inj_path =
        write_mods!(dir, "before_inj.ex", [
          {inj_mod,
           """
           defmacro __before_compile__(env) do
             Module.put_attribute(env.module, :compile, {:autoload, true})
             :ok
           end
           """}
        ])

      capture_io(:stderr, fn -> Code.compile_file(inj_path) end)

      before_path =
        write_mods!(dir, "before_compile_autoload.ex", [
          {ctx.module, "def version, do: 2\n@before_compile #{inspect(inj_mod)}"}
        ])

      assert {:error, {:compile, [_ | _]}} = quiet_reload(server, before_path)
      assert ctx.module.version() == 1

      # Concurrent reloads across supervisors are serialized so CompileGuard is never cleared.
      server2 = start([safe_mode: true], :ps_concurrent_2)
      other_mod = fresh_mod("FakeProduct.ConcurrentOther")

      slow_path =
        write_mods!(dir, "slow_autoload.ex", [
          {ctx.module,
           "Process.sleep(100)\n@opts [autoload: true]\n@compile @opts\ndef version, do: 2"}
        ])

      other_path = write_mods!(dir, "concurrent_other.ex", [{other_mod, "def ok, do: :ok"}])

      # Keep both tasks inside one capture block so they genuinely race on reload_module.
      capture_log(fn ->
        capture_io(:stderr, fn ->
          t1 = Task.async(fn -> ProductSupervisor.reload_module(server, slow_path) end)
          t2 = Task.async(fn -> ProductSupervisor.reload_module(server2, other_path) end)

          assert {:error, {:compile, [_ | _]}} = Task.await(t1, 10_000)
          assert {:ok, [^other_mod]} = Task.await(t2, 10_000)
        end)
      end)

      assert ctx.module.version() == 1
      stop_supervised!(:ps_concurrent_2)
    end

    test "reloaded modules preserve __DIR__/__ENV__.file and see prior reloads and compile_env",
         %{tmp_dir: dir} do
      server = start(safe_mode: true, namespace: FakeProduct)
      struct_mod = fresh_mod("FakeProduct.StructA")
      user_mod = fresh_mod("FakeProduct.StructB")
      env_key = :"ps_reload_compile_env_#{System.unique_integer([:positive])}"

      Application.put_env(:helyx_plugins, env_key, :configured_value)
      on_exit(fn -> Application.delete_env(:helyx_plugins, env_key) end)

      a_path = write_mods!(dir, "a.ex", [{struct_mod, "defstruct [:value]"}])

      b_path =
        write_mods!(dir, "source_tree/b.ex", [
          {user_mod,
           """
           @compiled_dir __DIR__
           @compiled_file __ENV__.file
           @cfg Application.compile_env(:helyx_plugins, #{inspect(env_key)}, :default_value)
           @mix_env Mix.env()
           def compiled_dir, do: @compiled_dir
           def compiled_file, do: @compiled_file
           def make(v), do: %#{inspect(struct_mod)}{value: {v, @cfg, @mix_env}}
           """}
        ])

      assert {:ok, [^struct_mod]} = quiet_reload(server, a_path)
      assert {:ok, [^user_mod]} = quiet_reload(server, b_path)

      assert user_mod.make(42) == struct!(struct_mod, value: {42, :configured_value, :test})
      assert user_mod.compiled_dir() == Path.dirname(Path.expand(b_path))
      refute user_mod.compiled_dir() =~ "helyx-reload-"
      assert user_mod.compiled_file() == Path.expand(b_path)
    end

    test "aborts a hanging compile after compile_timeout_ms without wedging the supervisor",
         %{tmp_dir: dir} do
      # The same deadline must allow the successful retry under load.
      server = start(safe_mode: true, compile_timeout_ms: 2_000)
      hang_mod = fresh_mod("FakeProduct.Hang")

      hang_path =
        write_mods!(dir, "hang.ex", [{hang_mod, "Process.sleep(60_000)\ndef ok, do: :ok"}])

      assert {:error, :compile_timeout} = quiet_reload(server, hang_path)
      assert Process.alive?(server)
      assert %{mode: :safe} = ProductSupervisor.status(server)
      refute :code.is_loaded(hang_mod)

      # Compiler workers were killed cleanly so an immediate retry of the same module succeeds.
      write_mods!(dir, "hang.ex", [{hang_mod, "def ok, do: :fixed"}])
      assert {:ok, [^hang_mod]} = quiet_reload(server, hang_path)
      assert hang_mod.ok() == :fixed
    end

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
