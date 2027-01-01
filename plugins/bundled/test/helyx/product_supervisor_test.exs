defmodule Helyx.ProductSupervisorTest do
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]

  alias Helyx.{Context, Core, Message, ProductSupervisor, Session, Sessions}
  alias Helyx.Message.ToolCall
  alias Helyx.ModelContext.Product, as: ProductContext
  alias Helyx.ProductSupervisor.Reloader
  alias Helyx.Provider.Fake
  alias Helyx.Tool.Product, as: ProductTool

  @moduletag :tmp_dir

  defmodule DemoTool do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "demo_ping"
    @impl true
    def description, do: "returns pong"
    @impl true
    def parameters, do: %{"type" => "object", "properties" => %{}}
    @impl true
    def run(_args, _cwd), do: {:ok, "pong"}
  end

  defmodule DemoWorker do
    use GenServer
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])
    @impl true
    def init(opts), do: {:ok, opts}

    @impl true
    def handle_cast(:crash_with_reason, _state),
      do: raise("the real cause: db missing (api_key=sk-secret1234567890)")
  end

  defmodule DemoProduct do
    def plugins, do: [DemoTool]
    def children, do: []
  end

  defp wait_until(fun, attempts \\ 40)
  defp wait_until(fun, 0), do: assert(fun.())

  defp wait_until(fun, attempts) do
    if fun.() do
      :ok
    else
      Process.sleep(25)
      wait_until(fun, attempts - 1)
    end
  end

  defmodule HeldResourceTool do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "held_resource"
    @impl true
    def description, do: "holds a resource handle until unblocked"
    @impl true
    def parameters, do: %{"type" => "object", "properties" => %{}}

    @impl true
    def run(_args, _cwd) do
      :ok = Helyx.Tool.hold(:res_handle)
      pid = Helyx.Core.plugin_config(Helyx.Tool.context().core, :held_notify)
      send(pid, {:holding_resource, self()})

      receive do
        :finish_hold -> {:ok, "done"}
      after
        2_000 -> {:ok, "timeout"}
      end
    end

    @impl true
    def release(_handles, _mode, _deadline), do: []
  end

  defmodule BrokenUserTextContext do
    @behaviour Helyx.ModelContext
    @impl true
    def build(context, _opts), do: context
    @impl true
    def user_text(_text, _opts), do: raise("broken user_text")
  end

  defmodule BrokenProductContext do
    @behaviour Helyx.ModelContext

    @impl true
    def build(_context, _opts) do
      raise RuntimeError, "broken product context api_key=sk-ctxsecret123456"
    end
  end

  describe "lifecycle, safe mode, tool, and model context" do
    test "crash-loop enters safe mode, disables product plugins, persists state_file, and exposes recovery via Tool.Product + ModelContext.Product",
         %{tmp_dir: dir} do
      core = :"ps_core_#{System.unique_integer([:positive])}"
      sup_name = :"ps_sup_#{System.unique_integer([:positive])}"
      worker_name = :"ps_worker_#{System.unique_integer([:positive])}"
      state_file = Path.join(dir, "safe_mode.json")
      parent = self()

      start_supervised!(
        {Core,
         name: core,
         plugins: [Fake, ProductTool, ProductContext],
         plugin_config: %{product_tool: [supervisor: sup_name]}}
      )

      sup =
        start_supervised!(
          {ProductSupervisor,
           name: sup_name,
           core: core,
           product_plugins: [DemoTool],
           children: [{DemoWorker, name: worker_name}],
           state_file: state_file,
           max_restarts: 1,
           max_seconds: 5,
           compiler: nil,
           on_error: fn reason -> send(parent, {:product_err, reason}) end}
        )

      assert %{mode: :full, running: true, plugins: [DemoTool]} = ProductSupervisor.status(sup)
      assert is_pid(Process.whereis(worker_name))
      assert DemoTool in Core.plugins(core, Helyx.Tool)

      # Live session stays up through a product crash-loop and sees safe-mode status.
      model = "ps_model_#{System.unique_integer([:positive])}"
      {:ok, session} = Session.start(core, model: "fake/#{model}", cwd: dir)
      {:ok, _snap, ref} = Session.subscribe(session)

      # Crash the product worker deterministically past max_restarts (1 in 5s) without blind sleeps.
      # First crash restarts the worker; wait for the new pid before triggering the second crash.
      pid1 = Process.whereis(worker_name)
      assert is_pid(pid1)
      ref1 = Process.monitor(pid1)
      GenServer.cast(pid1, :crash_with_reason)
      assert_receive {:DOWN, ^ref1, :process, ^pid1, _}, 2_000

      wait_until(fn ->
        case Process.whereis(worker_name) do
          pid when is_pid(pid) and pid != pid1 ->
            case Process.info(pid, :monitored_by) do
              {:monitored_by, pids} -> sup in pids
              _ -> false
            end

          _ ->
            false
        end
      end)

      pid2 = Process.whereis(worker_name)
      ref2 = Process.monitor(pid2)
      GenServer.cast(pid2, :crash_with_reason)
      assert_receive {:DOWN, ^ref2, :process, ^pid2, _}, 2_000

      assert_receive {:product_err, {:child_crashed, DemoWorker, _}}, 5_000

      wait_until(fn ->
        ProductSupervisor.status(sup).mode == :safe
      end)

      status = ProductSupervisor.status(sup)
      assert status.mode == :safe
      refute status.running
      assert status.plugins == []
      assert status.last_error =~ "the real cause: db missing"
      refute status.last_error =~ "sk-secret1234567890"
      assert File.exists?(state_file)
      refute File.read!(state_file) =~ "sk-secret1234567890"
      refute DemoTool in Core.plugins(core, Helyx.Tool)

      # ModelContext.Product injects safe-mode status into both system and ephemeral user message.
      ctx = %Context{messages: [Message.user("what broke?")], tools: []}

      {:ok, model_ref} = Helyx.ModelRef.parse("fake/#{model}")

      built =
        ProductContext.build(ctx,
          core: core,
          cwd: dir,
          model: model_ref,
          session_id: "s1"
        )

      assert built.system =~ "Product runtime status"
      assert built.system =~ "Mode: safe"
      assert Enum.any?(built.messages, &(Message.text(&1) =~ "Product runtime status"))

      # Tool.Product works from the live session: status, reload (:compiler_unavailable), restart_full.
      tc_status = %ToolCall{id: "t1", name: "product", arguments: %{"action" => "status"}}
      tc_reload = %ToolCall{id: "t2", name: "product", arguments: %{"action" => "reload"}}
      tc_restart = %ToolCall{id: "t3", name: "product", arguments: %{"action" => "restart_full"}}
      :ok = Fake.script(core, model, [[tc_status, tc_reload, tc_restart], ["Recovered."]])
      :ok = Session.prompt(session, "recover product")
      events = collect_until(:turn_end)

      results =
        events
        |> of_type(:tool_execution_end)
        |> Map.new(fn %{message: m} -> {m.tool_call_id, {m.is_error, Message.text(m)}} end)

      assert {false, status_json} = results["t1"]

      assert %{
               "mode" => "safe",
               "can_reload" => false,
               "versions" => %{"helyx" => _, "helyx_plugins" => _}
             } =
               JSON.decode!(status_json)

      assert {true, reload_err} = results["t2"]
      assert reload_err =~ "compilation unavailable"
      assert {false, "Restarted in full mode."} = results["t3"]

      assert %{mode: :full, running: true, plugins: [DemoTool]} = ProductSupervisor.status(sup)
      refute File.exists?(state_file)
      assert DemoTool in Core.plugins(core, Helyx.Tool)

      # Manual enter_safe_mode persists state_file so a fresh supervisor boots in :safe mode.
      assert :ok = ProductSupervisor.enter_safe_mode(sup)
      assert File.exists?(state_file)
      stop_supervised!(ProductSupervisor)

      sup2 =
        start_supervised!(
          {ProductSupervisor,
           name: :"ps_sup2_#{System.unique_integer([:positive])}",
           core: core,
           product_module: DemoProduct,
           state_file: state_file}
        )

      assert %{mode: :safe, last_error: "manual", plugins: []} = ProductSupervisor.status(sup2)
      assert :ok = ProductSupervisor.restart_full(sup2)
      assert %{mode: :full, plugins: [DemoTool]} = ProductSupervisor.status(sup2)

      # Bad child spec (module without child_spec/1) and missing product_module enter :safe cleanly.
      bad_sup =
        start_supervised!(
          {ProductSupervisor,
           name: :"ps_bad_child_#{System.unique_integer([:positive])}", children: [Enum]},
          id: :bad_child_sup
        )

      assert %{mode: :safe, running: false} = ProductSupervisor.status(bad_sup)

      missing_sup =
        start_supervised!(
          {ProductSupervisor,
           name: :"ps_missing_mod_#{System.unique_integer([:positive])}",
           product_module: Elixir.NonExistentProductMod999},
          id: :missing_mod_sup
        )

      assert %{mode: :safe, last_error: missing_err} = ProductSupervisor.status(missing_sup)
      assert missing_err =~ "not loaded"

      # Compile error formatting preserves the tail (CompileError) and normal identifiers,
      # exposes known Core error reasons, and omits MatchError terms carrying credentials.
      long_out =
        String.duplicate("warning: unused var\n", 300) <>
          "** (CompileError) lib/skills_section.ex:3 undefined function skip_validation/1"

      formatted = ProductSupervisor.format_error({:compile_failed, 1, long_out})
      assert formatted =~ "CompileError"
      assert formatted =~ "lib/skills_section.ex:3"
      assert formatted =~ "skip_validation/1"

      assert ProductSupervisor.format_error({:tool_unavailable, "weather", "WEATHER_KEY missing"}) =~
               "WEATHER_KEY missing"

      assert ProductSupervisor.format_error({:duplicate_tool_name, "bash"}) =~ "bash"

      assert ProductSupervisor.format_error(
               {:plugin_callback_failed, %RuntimeError{message: "boom"}}
             ) =~ "boom"

      match_err = %MatchError{term: %{access_token: "top-secret-xyz987"}}
      match_formatted = ProductSupervisor.format_error({:children_callback_failed, match_err})
      assert match_formatted =~ "MatchError"
      refute match_formatted =~ "top-secret-xyz987"

      # ArgumentError (e.g. Keyword.validate!/2 with raw map) omits rejected values.
      arg_err = %ArgumentError{
        message: ~s(expected keyword list, got: %{"access_token" => "tok-secret-999"})
      }

      arg_formatted = ProductSupervisor.format_error({:children_callback_failed, arg_err})
      assert arg_formatted =~ "ArgumentError"
      refute arg_formatted =~ "tok-secret-999"

      # Compiler diagnostics redact Elixir map secrets, Req list headers, tuple headers,
      # Basic/Digest auth, escaped quotes, secret_key_base, and URL userinfo (incl. empty user)
      # while preserving syntax error tokens.
      compile_diag =
        ~s|** (MatchError) no match of right hand side value: %{"access_token" => "compile-secret-777", "password" => "pa\\"ss-secret-888", "authorization" => ["Basic req-secret-111"]}\n{"authorization", "Basic tuple-secret-333"}\n{"authorization", ["Basic tuple-list-secret-777"]}\nAuthorization: Basic dXNlcjpwYXNzOTk5==\nAuthorization: Digest username="alice", realm="app", nonce="n", response="digest-secret-222"\nsecret_key_base: "keybase-secret-444"\npostgres://admin:pg-secret-555@db.local/app\nredis://:redis-secret-666@127.0.0.1:6379\nunexpected token: ) (column 5)|

      diag_formatted = ProductSupervisor.format_error({:compile_failed, 1, compile_diag})
      refute diag_formatted =~ "compile-secret-777"
      refute diag_formatted =~ "ss-secret-888"
      refute diag_formatted =~ "req-secret-111"
      refute diag_formatted =~ "tuple-secret-333"
      refute diag_formatted =~ "tuple-list-secret-777"
      refute diag_formatted =~ "dXNlcjpwYXNzOTk5"
      refute diag_formatted =~ "digest-secret-222"
      refute diag_formatted =~ "keybase-secret-444"
      refute diag_formatted =~ "pg-secret-555"
      refute diag_formatted =~ "redis-secret-666"
      assert diag_formatted =~ "unexpected token: )"

      # A raising product ModelContext enters safe mode and restores bare ModelContext for chat recovery.
      core_mc = :"ps_mc_#{System.unique_integer([:positive])}"
      sup_mc_name = :"ps_mc_sup_#{System.unique_integer([:positive])}"
      mc_model = "mc_model_#{System.unique_integer([:positive])}"

      start_supervised!(
        {Core,
         name: core_mc,
         plugins: [Fake, ProductContext],
         plugin_config: %{product_tool: [supervisor: sup_mc_name]}},
        id: :mc_core
      )

      :ok = Fake.script(core_mc, mc_model, [["recovered"]])

      sup_mc =
        start_supervised!(
          {ProductSupervisor,
           name: sup_mc_name, core: core_mc, product_plugins: [BrokenProductContext]},
          id: :mc_sup
        )

      {:ok, s_mc} =
        Session.start(core_mc, model: "fake/#{mc_model}", model_context: BrokenProductContext)

      {:ok, _snap, ref_mc} = Session.subscribe(s_mc)

      # First prompt fails inside BrokenProductContext.build/2 and trips safe mode without leaking secrets.
      :ok = Session.prompt(s_mc, "first")
      ev1 = collect_until(:turn_end)
      mc_turn_end = Enum.find(ev1, &(&1.type == :turn_end))
      assert mc_turn_end.data.outcome == :error
      refute mc_turn_end.data.error =~ "sk-ctxsecret123456"

      mc_status = ProductSupervisor.status(sup_mc)
      assert mc_status.mode == :safe
      assert mc_status.last_error =~ "BrokenProductContext"
      refute mc_status.last_error =~ "sk-ctxsecret123456"
      assert mc_status.plugins == []

      # Stale failure report from an older generation does NOT knock a restarted product back into safe mode.
      assert :ok = ProductSupervisor.restart_full(sup_mc)
      assert ProductSupervisor.status(sup_mc).mode == :full
      send(sup_mc, {:product_plugin_failed, 0, BrokenProductContext, :stale_boom})
      assert ProductSupervisor.status(sup_mc).mode == :full
      assert :ok = ProductSupervisor.enter_safe_mode(sup_mc)

      # Second prompt succeeds immediately on the restored bare ProductContext.
      :ok = Session.prompt(s_mc, "second")
      ev2 = collect_until(:turn_end)
      assert Enum.any?(ev2, &(&1.type == :turn_end and &1.data.outcome == :done))

      # WebSocket Ops maps :product_context_failed from user_text/2 cleanly to "failed" without crashing.
      assert :ok = Core.set_product_plugins(core_mc, [BrokenUserTextContext])

      {:ok, s_ws} =
        Session.start(core_mc, model: "fake/#{mc_model}", model_context: BrokenUserTextContext)

      ws_state = %{
        core: core_mc,
        extensions: %{ops: %{}},
        scope: nil,
        hub: nil,
        sessions_dir: nil,
        push: nil
      }

      {:ok, bound} =
        Helyx.Transport.WebSocket.Ops.bind(
          ws_state,
          "prompt",
          %{"session" => s_ws.id, "text" => "hi"}
        )

      assert {:error, "failed", _} = Helyx.Transport.WebSocket.Ops.run(bound.call)
      :ok = Sessions.stop(s_ws)

      Process.demonitor(ref_mc, [:flush])
      :ok = Sessions.stop(s_mc)

      Process.demonitor(ref, [:flush])
      :ok = Sessions.stop(session)
    end

    test "Reloader enforces namespace safety and non-destructive soft-purge check" do
      # Bare Helyx namespace is always rejected.
      assert {:error, {:invalid_namespace, Helyx}} = Reloader.normalize_namespace(Helyx)
      assert {:error, {:invalid_namespace, Helyx.Core}} = Reloader.normalize_namespace(Helyx.Core)
      assert {:ok, "Elixir.MyProduct"} = Reloader.normalize_namespace(MyProduct)

      # Non-destructive soft-purge check returns {:error, {:busy, [mod]}} without killing holder.
      mod = :"Elixir.HelyxTestBusyMod#{System.unique_integer([:positive])}"

      code1 = """
      defmodule #{inspect(mod)} do
        def hold(parent) do
          send(parent, :holding)
          receive do
            :release -> :ok
          end
        end
      end
      """

      [{^mod, bin1}] = Code.compile_string(code1)
      parent = self()
      holder = spawn(fn -> mod.hold(parent) end)
      assert_receive :holding, 1_000

      # Load v2 so v1 becomes old code still held by `holder`.
      :ok = :code.atomic_load([{mod, ~c"test2.beam", bin1}])

      plan = %{changed: [{mod, "test3.beam", bin1, <<1>>}], removed: [], all_hashes: %{}}
      assert {:error, {:busy, [^mod]}} = Reloader.check_soft_purge(plan)
      assert Process.alive?(holder)

      send(holder, :release)
      wait_until(fn -> not Process.alive?(holder) end)
      assert :ok = Reloader.check_soft_purge(plan)

      :code.soft_purge(mod)
      :code.delete(mod)
      :code.soft_purge(mod)

      # Live session holding a tool resource handle marks that tool module busy until released.
      core_h = :"ps_hold_#{System.unique_integer([:positive])}"
      model_h = "hold_m_#{System.unique_integer([:positive])}"

      start_supervised!(
        {Core, name: core_h, plugins: [Fake], plugin_config: %{held_notify: self()}},
        id: :hold_core
      )

      assert :ok = Core.set_product_plugins(core_h, [HeldResourceTool])
      tc_h = %ToolCall{id: "th1", name: "held_resource", arguments: %{}}
      :ok = Fake.script(core_h, model_h, [[tc_h], ["All clear."]])
      {:ok, s_h} = Session.start(core_h, model: "fake/#{model_h}")
      {:ok, _snap, ref_h} = Session.subscribe(s_h)

      :ok = Session.prompt(s_h, "hold")
      assert_receive {:holding_resource, tool_pid}, 1_000

      hold_plan = %{changed: [], removed: [HeldResourceTool], all_hashes: %{}}
      assert {:error, {:busy, [HeldResourceTool]}} = Reloader.check_soft_purge(hold_plan, core_h)

      send(tool_pid, :finish_hold)
      _ = collect_until(:turn_end)
      assert :ok = Reloader.check_soft_purge(hold_plan, core_h)

      Process.demonitor(ref_h, [:flush])
      :ok = Sessions.stop(s_h)
    end
  end

  describe "real mix compile live reload" do
    @tag :integration
    test "compiles into staging build, keeps running product on syntax error, adds/removes modules live, detects mix.exs changes, and blocks Helyx.* namespace",
         %{tmp_dir: dir} do
      uid = System.unique_integer([:positive])
      app = :"sample_prod_#{uid}"
      ns = "SampleProd#{uid}"
      prod_mod = Module.concat([ns])
      tool_a_mod = Module.concat([ns, "ToolA"])
      tool_b_mod = Module.concat([ns, "ToolB"])
      worker_mod = Module.concat([ns, "Worker"])
      worker_name = :"sample_worker_#{uid}"
      project_dir = Path.join(dir, "sample_prod")
      build_dir = Path.join(dir, "staging_build")

      on_exit(fn ->
        _ =
          :code.del_path(
            String.to_charlist(
              Path.join([build_dir, "active", "lib", Atom.to_string(app), "ebin"])
            )
          )

        for mod <- [prod_mod, tool_a_mod, tool_b_mod, worker_mod] do
          if :code.is_loaded(mod) != false do
            :code.soft_purge(mod)
            :code.delete(mod)
            :code.soft_purge(mod)
          end
        end
      end)

      dep_dir = Path.join(dir, "sample_dep")
      File.mkdir_p!(Path.join(dep_dir, "lib"))

      File.write!(
        Path.join(dep_dir, "mix.exs"),
        """
        defmodule SampleDep#{uid}.MixProject do
          use Mix.Project
          def project, do: [app: :sample_dep_#{uid}, version: "0.1.0", elixir: "~> 1.18"]
          def application, do: []
        end
        """
      )

      File.write!(
        Path.join(dep_dir, "lib/sample_dep.ex"),
        """
        defmodule SampleDep#{uid} do
          defstruct [:label]
          defmacro tag(v), do: quote(do: "dep:" <> unquote(v))
        end
        """
      )

      File.mkdir_p!(Path.join(project_dir, "lib"))
      File.mkdir_p!(Path.join(project_dir, "priv"))
      File.write!(Path.join(project_dir, "priv/greeting.txt"), "hello-from-priv")

      File.write!(
        Path.join(project_dir, "mix.exs"),
        """
        defmodule #{ns}.MixProject do
          use Mix.Project
          def project, do: [app: #{inspect(app)}, version: "0.1.0", elixir: "~> 1.18", deps: deps()]
          def application, do: []
          defp deps, do: [{:sample_dep_#{uid}, path: #{inspect(dep_dir)}}]
        end
        """
      )

      File.write!(
        Path.join(project_dir, "lib/worker.ex"),
        """
        defmodule #{ns}.Worker do
          use GenServer
          def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: #{inspect(worker_name)})
          @impl true
          def init(_opts), do: {:ok, :v1}
          @impl true
          def handle_call(:version, _from, state), do: {:reply, state, state}
        end
        """
      )

      File.write!(
        Path.join(project_dir, "lib/tool_a.ex"),
        """
        defmodule #{ns}.ToolA do
          require SampleDep#{uid}
          @behaviour Helyx.Tool
          @impl true
          def name, do: "sample_a"
          @impl true
          def description, do: "sample tool A"
          @impl true
          def parameters, do: %{"type" => "object", "properties" => %{}}
          @impl true
          def run(_args, _cwd), do: {:ok, SampleDep#{uid}.tag("v1_a")}
        end
        """
      )

      File.write!(
        Path.join(project_dir, "lib/product.ex"),
        """
        defmodule #{ns} do
          def plugins, do: [#{ns}.ToolA]
          def children do
            "hello-from-priv" = File.read!(Application.app_dir(#{inspect(app)}, "priv/greeting.txt"))
            [#{ns}.Worker]
          end
        end
        """
      )

      core = :"reload_core_#{uid}"
      start_supervised!({Core, name: core, plugins: [Fake]})

      sup =
        start_supervised!(
          {ProductSupervisor,
           core: core,
           product_module: prod_mod,
           project_dir: project_dir,
           app: app,
           build_dir: build_dir,
           namespace: ns,
           mix_env: "dev"}
        )

      # Initially in :safe mode because product_module is not loaded yet.
      assert %{mode: :safe} = ProductSupervisor.status(sup)

      # 1. Initial reload compiles project + path dep, loads ToolA + Worker, registers ToolA on live session.
      assert {:ok, %{loaded: loaded, unloaded: [], plugins: [^tool_a_mod]}} =
               ProductSupervisor.reload(sup)

      assert prod_mod in loaded
      assert tool_a_mod in loaded
      assert GenServer.call(worker_name, :version) == :v1

      model = "reload_model_#{uid}"
      {:ok, session} = Session.start(core, model: "fake/#{model}", cwd: dir)
      {:ok, _snap, ref} = Session.subscribe(session)

      tc_a = %ToolCall{id: "a1", name: "sample_a", arguments: %{}}
      :ok = Fake.script(core, model, [[tc_a], ["Done."]])
      :ok = Session.prompt(session, "run a")
      [%{message: msg_a}] = of_type(collect_until(:turn_end), :tool_execution_end)
      assert Message.text(msg_a) == "dep:v1_a"

      # 2. Syntax error leaves running worker and ToolA completely untouched.
      File.write!(Path.join(project_dir, "lib/tool_a.ex"), "defmodule #{ns}.ToolA do broken(")
      assert {:error, {:compile_failed, status, _out}} = ProductSupervisor.reload(sup)
      assert status != 0
      assert ProductSupervisor.status(sup).mode == :full
      assert GenServer.call(worker_name, :version) == :v1

      # 3. Replace ToolA with brand-new ToolB, delete lib/tool_a.ex, bump Worker to :v2.
      File.rm!(Path.join(project_dir, "lib/tool_a.ex"))

      File.write!(
        Path.join(project_dir, "lib/worker.ex"),
        """
        defmodule #{ns}.Worker do
          use GenServer
          def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: #{inspect(worker_name)})
          @impl true
          def init(_opts), do: {:ok, :v2}
          @impl true
          def handle_call(:version, _from, state), do: {:reply, state, state}
        end
        """
      )

      File.write!(
        Path.join(project_dir, "lib/tool_b.ex"),
        """
        defmodule #{ns}.ToolB do
          @behaviour Helyx.Tool
          @impl true
          def name, do: "sample_b"
          @impl true
          def description, do: "sample tool B"
          @impl true
          def parameters, do: %{"type" => "object", "properties" => %{}}
          @impl true
          def run(_args, _cwd), do: {:ok, "v2_b"}
        end
        """
      )

      File.write!(
        Path.join(project_dir, "lib/product.ex"),
        """
        defmodule #{ns} do
          def plugins, do: [#{ns}.ToolB]
          def children do
            "hello-from-priv" = File.read!(Application.app_dir(#{inspect(app)}, "priv/greeting.txt"))
            [#{ns}.Worker]
          end
        end
        """
      )

      assert {:ok, %{loaded: loaded2, unloaded: [^tool_a_mod], plugins: [^tool_b_mod]}} =
               ProductSupervisor.reload(sup)

      assert tool_b_mod in loaded2
      assert :code.is_loaded(tool_a_mod) == false
      # Removed module cannot be auto-reloaded from disk on a subsequent call.
      assert_raise UndefinedFunctionError, fn -> tool_a_mod.name() end
      assert GenServer.call(worker_name, :version) == :v2

      tc_b = %ToolCall{id: "b1", name: "sample_b", arguments: %{}}
      :ok = Fake.script(core, model, [[tc_b], ["Done."]])
      :ok = Session.prompt(session, "run b")
      [%{message: msg_b}] = of_type(collect_until(:turn_end), :tool_execution_end)
      assert Message.text(msg_b) == "v2_b"

      # 4. Forbidden Helyx.* namespace module is refused before stopping running product,
      # and remains unloadable because staging ebin is kept off the VM code path.
      evil_mod = Module.concat(["Helyx", "Evil#{uid}"])
      File.write!(Path.join(project_dir, "lib/evil.ex"), "defmodule Helyx.Evil#{uid}, do: :bad\n")
      assert {:error, {:forbidden_namespace, _}} = ProductSupervisor.reload(sup)
      assert {:error, :nofile} = Code.ensure_loaded(evil_mod)
      assert GenServer.call(worker_name, :version) == :v2
      File.rm!(Path.join(project_dir, "lib/evil.ex"))

      # 5. Editing mix.exs triggers :deps_changed ("restart required") without touching product;
      # after restarting the supervisor on the same staging build_dir, reload detects the new
      # deps fingerprint and compiles the added path dependency cleanly.
      dep2_dir = Path.join(dir, "sample_dep2")
      File.mkdir_p!(Path.join(dep2_dir, "lib"))

      File.write!(
        Path.join(dep2_dir, "mix.exs"),
        """
        defmodule SampleDep2#{uid}.MixProject do
          use Mix.Project
          def project, do: [app: :sample_dep2_#{uid}, version: "0.1.0", elixir: "~> 1.18"]
          def application, do: []
        end
        """
      )

      File.write!(
        Path.join(dep2_dir, "lib/sample_dep2.ex"),
        "defmodule SampleDep2#{uid}, do: defmacro ok, do: \"dep2_ok\"\n"
      )

      File.write!(
        Path.join(project_dir, "mix.exs"),
        """
        defmodule #{ns}.MixProject do
          use Mix.Project
          def project, do: [app: #{inspect(app)}, version: "0.1.0", elixir: "~> 1.18", deps: deps()]
          def application, do: []
          defp deps, do: [{:sample_dep_#{uid}, path: #{inspect(dep_dir)}}, {:sample_dep2_#{uid}, path: #{inspect(dep2_dir)}}]
        end
        """
      )

      assert {:error, :deps_changed} = ProductSupervisor.reload(sup)
      assert GenServer.call(worker_name, :version) == :v2

      stop_supervised!(ProductSupervisor)

      File.write!(
        Path.join(project_dir, "lib/tool_b.ex"),
        """
        defmodule #{ns}.ToolB do
          require SampleDep2#{uid}
          @behaviour Helyx.Tool
          @impl true
          def name, do: "sample_b"
          @impl true
          def description, do: "sample tool B v3"
          @impl true
          def parameters, do: %{"type" => "object", "properties" => %{}}
          @impl true
          def run(_args, _cwd), do: {:ok, SampleDep2#{uid}.ok()}
        end
        """
      )

      sup_restarted =
        start_supervised!(
          {ProductSupervisor,
           core: core,
           product_module: prod_mod,
           project_dir: project_dir,
           app: app,
           build_dir: build_dir,
           namespace: ns,
           mix_env: "dev"},
          id: :restarted_prod_sup
        )

      assert {:ok, %{loaded: loaded3, plugins: [^tool_b_mod]}} =
               ProductSupervisor.reload(sup_restarted)

      assert tool_b_mod in loaded3

      # 6. Deleting a module AFTER a supervisor restart still knows its hash from active ebin
      # and unloads it cleanly so it cannot be called.
      File.rm!(Path.join(project_dir, "lib/tool_b.ex"))

      File.write!(
        Path.join(project_dir, "lib/product.ex"),
        """
        defmodule #{ns} do
          def plugins, do: []
          def children do
            "hello-from-priv" = File.read!(Application.app_dir(#{inspect(app)}, "priv/greeting.txt"))
            [#{ns}.Worker]
          end
        end
        """
      )

      assert {:ok, %{unloaded: [^tool_b_mod], plugins: []}} =
               ProductSupervisor.reload(sup_restarted)

      assert {:error, :nofile} = Code.ensure_loaded(tool_b_mod)
      assert_raise UndefinedFunctionError, fn -> tool_b_mod.name() end

      # 7. A module rejected by :code.atomic_load/1 (e.g. @on_load) is NOT published into
      # active_ebin and stays unloadable.
      on_load_mod = Module.concat(ns, "WithOnLoad")

      File.write!(
        Path.join(project_dir, "lib/with_on_load.ex"),
        """
        defmodule #{ns}.WithOnLoad do
          @on_load :init
          def init, do: :ok
          def ping, do: :pong
        end
        """
      )

      assert {:error, {:atomic_load_failed, _}} = ProductSupervisor.reload(sup_restarted)
      assert {:error, :nofile} = Code.ensure_loaded(on_load_mod)
      File.rm!(Path.join(project_dir, "lib/with_on_load.ex"))
      assert {:ok, _} = ProductSupervisor.reload(sup_restarted)

      # 8. Simulated VM restart booting newer code (v3) while stale active/ holds v2:
      # reverting source to v2 and calling reload loads v2 instead of reporting a no-op.
      worker_mod = Module.concat(ns, "Worker")
      active_ebin = Path.join([build_dir, "active", "lib", Atom.to_string(app), "ebin"])
      boot_app_dir = Path.join([dir, "boot_v3", "lib", Atom.to_string(app)])
      boot_ebin = Path.join(boot_app_dir, "ebin")
      File.mkdir_p!(boot_ebin)
      File.ln_s!(Path.join(project_dir, "priv"), Path.join(boot_app_dir, "priv"))
      stop_supervised!(:restarted_prod_sup)
      _ = :code.del_path(String.to_charlist(active_ebin))

      :code.delete(worker_mod)
      :code.purge(worker_mod)

      [{^worker_mod, v3_bin}] =
        Code.compile_string("""
        defmodule #{ns}.Worker do
          use GenServer
          def start_link(_), do: GenServer.start_link(__MODULE__, :ok, name: #{inspect(worker_name)})
          def init(:ok), do: {:ok, :v3}
          def handle_call(:version, _from, v), do: {:reply, v, v}
        end
        """)

      v3_beam = Path.join(boot_ebin, Atom.to_string(worker_mod) <> ".beam")
      File.write!(v3_beam, v3_bin)
      :code.add_patha(String.to_charlist(boot_ebin))
      :code.delete(worker_mod)
      :code.purge(worker_mod)
      {:module, ^worker_mod} = :code.load_binary(worker_mod, String.to_charlist(v3_beam), v3_bin)

      sup_vm2 =
        start_supervised!(
          {ProductSupervisor,
           core: core,
           product_module: prod_mod,
           project_dir: project_dir,
           app: app,
           build_dir: build_dir,
           namespace: ns,
           mix_env: "dev"},
          id: :vm2_prod_sup
        )

      assert GenServer.call(worker_name, :version) == :v3
      assert {:ok, %{loaded: loaded_revert}} = ProductSupervisor.reload(sup_vm2)
      assert worker_mod in loaded_revert
      assert GenServer.call(worker_name, :version) == :v2
      _ = :code.del_path(String.to_charlist(boot_ebin))

      # 9. During reload child startup, product plugins are disabled BEFORE new code is loaded
      # so no live session can dispatch v2 tools without v2 hooks.
      probe_parent = self()
      probe_key = :"reload_probe_#{uid}"
      :persistent_term.put(probe_key, {probe_parent, core})
      on_exit(fn -> :persistent_term.erase(probe_key) end)

      File.write!(
        Path.join(project_dir, "lib/worker.ex"),
        """
        defmodule #{ns}.Worker do
          use GenServer
          def start_link(_), do: GenServer.start_link(__MODULE__, :ok, name: #{inspect(worker_name)})
          def init(:ok) do
            {parent, core_name} = :persistent_term.get(#{inspect(probe_key)})
            send(parent, {:plugins_during_child_start, Helyx.Core.product_plugins(core_name).enabled})
            {:ok, :v4}
          end
          def handle_call(:version, _from, v), do: {:reply, v, v}
        end
        """
      )

      assert {:ok, _} = ProductSupervisor.reload(sup_vm2)
      assert_receive {:plugins_during_child_start, false}, 1_000
      assert GenServer.call(worker_name, :version) == :v4

      # 10. Rapid equal-size source edit & module rename within the same 1-second timestamp
      # recompiles cleanly and unloads the renamed old module without leaving stale .beam files.
      rename_path = Path.join(project_dir, "lib/rename_mod.ex")
      rename_a = Module.concat(ns, "RenameA")
      rename_b = Module.concat(ns, "RenameB")
      rename_a_src = "defmodule #{ns}.RenameA, do: def v, do: :a\n"
      rename_b_src = "defmodule #{ns}.RenameB, do: def v, do: :b\n"
      assert byte_size(rename_a_src) == byte_size(rename_b_src)
      File.write!(rename_path, rename_a_src)
      assert {:ok, _} = ProductSupervisor.reload(sup_vm2)
      assert rename_a.v() == :a

      worker_path = Path.join(project_dir, "lib/worker.ex")
      {:ok, %{mtime: prev_mtime}} = File.stat(worker_path, time: :posix)
      {:ok, %{mtime: prev_rm_mtime}} = File.stat(rename_path, time: :posix)
      v4_src = File.read!(worker_path)
      v5_src = String.replace(v4_src, ":v4", ":v5")
      assert byte_size(v4_src) == byte_size(v5_src)
      File.write!(worker_path, v5_src)
      File.touch!(worker_path, prev_mtime)
      File.write!(rename_path, rename_b_src)
      File.touch!(rename_path, prev_rm_mtime)

      assert {:ok, %{loaded: loaded_same_sec, unloaded: unloaded_same_sec}} =
               ProductSupervisor.reload(sup_vm2)

      assert worker_mod in loaded_same_sec
      assert rename_b in loaded_same_sec
      assert rename_a in unloaded_same_sec
      assert {:error, :nofile} = Code.ensure_loaded(rename_a)
      assert rename_b.v() == :b
      assert GenServer.call(worker_name, :version) == :v5
      File.rm!(rename_path)

      # 11. If active_ebin publication fails AFTER :code.atomic_load/1 succeeds, reload enters
      # :safe mode and preserves pending module removals for the subsequent retry reload.
      helper_mod = Module.concat(ns, "TempHelper")
      helper_path = Path.join(project_dir, "lib/temp_helper.ex")
      File.write!(helper_path, "defmodule #{ns}.TempHelper, do: def hi, do: :hi\n")
      assert {:ok, %{loaded: loaded_helper}} = ProductSupervisor.reload(sup_vm2)
      assert helper_mod in loaded_helper
      assert helper_mod.hi() == :hi

      File.rm!(helper_path)
      File.write!(worker_path, String.replace(v5_src, ":v5", ":v6"))
      active_root = Path.join(build_dir, "active")
      File.rm_rf!(active_root)
      File.write!(active_root, "block mkdir")
      assert {:error, {:publish_after_load_failed, _}} = ProductSupervisor.reload(sup_vm2)
      assert ProductSupervisor.status(sup_vm2).mode == :safe

      # Retry after clearing the disk failure: TempHelper must now be unloaded cleanly!
      File.rm!(active_root)
      assert {:ok, %{unloaded: unloaded_retry}} = ProductSupervisor.reload(sup_vm2)
      assert helper_mod in unloaded_retry
      assert {:error, :nofile} = Code.ensure_loaded(helper_mod)
      assert GenServer.call(worker_name, :version) == :v6

      # 12. Cold-build retry after an equal-size source edit during compile clears stale app output.
      stop_supervised!(:vm2_prod_sup)
      cold_build_dir = Path.join(dir, "cold_retry_build")
      v6_src = File.read!(worker_path)
      v7_src = String.replace(v6_src, ":v6", ":v7")
      assert byte_size(v6_src) == byte_size(v7_src)
      v7_tmp = Path.join(dir, "worker_v7.ex")
      marker = Path.join(dir, "cold_mutated.flag")
      File.write!(v7_tmp, v7_src)
      mix_exe = System.find_executable("mix")
      wrapper = Path.join(dir, "mutating_mix.sh")

      File.write!(
        wrapper,
        """
        #!/usr/bin/env bash
        set -e
        #{inspect(mix_exe)} "$@"
        if [ ! -f #{inspect(marker)} ]; then
          touch #{inspect(marker)}
          ref=$(mktemp)
          touch -r #{inspect(worker_path)} "$ref"
          cp #{inspect(v7_tmp)} #{inspect(worker_path)}
          touch -r "$ref" #{inspect(worker_path)}
          rm -f "$ref"
        fi
        """
      )

      File.chmod!(wrapper, 0o755)

      sup_cold =
        start_supervised!(
          {ProductSupervisor,
           core: core,
           product_module: prod_mod,
           project_dir: project_dir,
           app: app,
           build_dir: cold_build_dir,
           namespace: ns,
           compiler: wrapper,
           mix_env: "dev"},
          id: :cold_prod_sup
        )

      assert {:error, :sources_changed} = ProductSupervisor.reload(sup_cold)
      assert GenServer.call(worker_name, :version) == :v6
      assert {:ok, %{loaded: loaded_v7}} = ProductSupervisor.reload(sup_cold)
      assert worker_mod in loaded_v7
      assert GenServer.call(worker_name, :version) == :v7

      # 13. Stopping ProductSupervisor disables product plugins in Core before stopping children.
      stop_supervised!(:cold_prod_sup)
      assert Core.product_plugins(core).enabled == false

      Process.demonitor(ref, [:flush])
      :ok = Sessions.stop(session)
    end

    test "versioned guides compile cleanly and Product tool/context expose self-awareness safely",
         %{tmp_dir: dir} do
      # 1. Tool.Product serves every guide topic (with live BEAM API reference) and allowlisted API modules.
      for topic <- ProductTool.guide_topics() do
        assert {:ok, content} = ProductTool.run(%{"action" => "guide", "topic" => topic}, dir)
        assert String.length(content) > 100
      end

      assert {:ok, extend_doc} = ProductTool.run(%{"action" => "guide", "topic" => "extend"}, dir)
      assert extend_doc =~ "## Live API Reference (from loaded BEAM)"
      assert extend_doc =~ "### `Helyx.Transport.WebSocket.Extension`"
      assert extend_doc =~ "@callback ops("
      assert extend_doc =~ "### `Helyx.Changes`"

      assert {:ok, safety_doc} =
               ProductTool.run(%{"action" => "guide", "topic" => "reload_and_safety"}, dir)

      assert safety_doc =~ "### `Helyx.ProductSupervisor`"

      assert {:ok, ui_doc} =
               ProductTool.run(%{"action" => "guide", "topic" => "ui_screens"}, dir)

      assert ui_doc =~ "## Helyx.UI Catalog (v1)"
      assert ui_doc =~ "## Live API Reference (from loaded BEAM)"
      assert ui_doc =~ "### `Helyx.UI`"
      assert ui_doc =~ "### `Helyx.UI.Screen`"
      assert ui_doc =~ "### `Helyx.UI.Extension`"

      for mod_name <- Helyx.ProductControl.api_modules() do
        assert {:ok, doc} = ProductTool.run(%{"action" => "guide", "topic" => mod_name}, dir)
        assert doc =~ "### `#{mod_name}`"
      end

      assert {:ok, tool_doc} =
               ProductTool.run(%{"action" => "guide", "topic" => "Helyx.Tool"}, dir)

      assert tool_doc =~ "@callback run("
      assert tool_doc =~ "@spec hold("

      assert {:ok, hook_doc} =
               ProductTool.run(%{"action" => "guide", "topic" => "Helyx.Hook"}, dir)

      assert hook_doc =~ "@callback before_tool("
      assert hook_doc =~ "@spec ask("

      assert {:ok, ext_doc} =
               ProductTool.run(
                 %{"action" => "guide", "topic" => "Helyx.Transport.WebSocket.Extension"},
                 dir
               )

      assert ext_doc =~
               "# Declare additional optional start parameters. (optional)\n@callback start_params("

      assert ext_doc =~ "(optional)\n@callback prepare_start("

      assert {:error, msg} = ProductTool.run(%{"action" => "guide"}, dir)
      assert msg =~ "topic"

      for bad_topic <- ["../secret", "Helyx.DoesNotExist", "extensions"] do
        assert {:error, _} = ProductTool.run(%{"action" => "guide", "topic" => bad_topic}, dir)
      end

      # 2. Every Elixir block in priv/guides/*.md compiles with zero warnings and passes live validators.
      guides_dir = Application.app_dir(:helyx_plugins, "priv/guides")
      uid = System.unique_integer([:positive])
      ns = "GuideCheck#{uid}"

      {compiled_mods, snippet_blocks} =
        for topic <- ProductTool.guide_topics(),
            raw = File.read!(Path.join(guides_dir, "#{topic}.md")),
            [_, block] <- Regex.scan(~r/```elixir\n(.*?)\n```/s, raw),
            reduce: {[], []} do
          {mods_acc, snips_acc} ->
            code = String.replace(block, "MyProduct", ns)

            if String.contains?(block, "defmodule ") do
              {mods, diagnostics} =
                Code.with_diagnostics(fn -> Code.compile_string(code, "#{topic}.md") end)

              assert diagnostics == [],
                     "guide #{topic}.md produced compiler diagnostics: #{inspect(diagnostics)}"

              {mods_acc ++ Enum.map(mods, &elem(&1, 0)), snips_acc}
            else
              {mods_acc, snips_acc ++ [{topic, code}]}
            end
        end

      on_exit(fn ->
        for mod <- compiled_mods do
          :code.soft_purge(mod)
          :code.delete(mod)
          :code.soft_purge(mod)
        end
      end)

      follow_ups_mod = Module.concat(ns, "Tools.FollowUps")
      audit_hook_mod = Module.concat(ns, "Hooks.AuditTool")
      notes_ext_mod = Module.concat(ns, "Extensions.Notes")
      registry_mod = Module.concat(ns, "RegistryExample")
      items_screen_mod = Module.concat(ns, "Screens.Items")
      ui_ext_example_mod = Module.concat(ns, "UIExtensionExample")
      assert follow_ups_mod in compiled_mods
      assert audit_hook_mod in compiled_mods
      assert notes_ext_mod in compiled_mods
      assert registry_mod in compiled_mods
      assert items_screen_mod in compiled_mods
      assert ui_ext_example_mod in compiled_mods

      for {topic, snippet} <- snippet_blocks do
        {_val, diagnostics} =
          Code.with_diagnostics(fn ->
            Code.eval_string("import ExUnit.Assertions\n" <> snippet, [], file: "#{topic}.md")
          end)

        assert diagnostics == [],
               "guide #{topic}.md snippet produced diagnostics: #{inspect(diagnostics)}"
      end

      # Boot the compiled guide product through a real ProductSupervisor (`children/1`,
      # `plugins/0`, `wire_extensions/0`) so app.db is created inside the test `dir`.
      guide_core = :"guide_core_#{uid}"
      guide_sup = :"guide_sup_#{uid}"
      guide_db = Module.concat(ns, "DB")

      start_supervised!(
        {Core,
         name: guide_core,
         plugins: [Fake],
         plugin_config: %{product_db: [db: guide_db, data_dir: dir]}},
        id: :guide_core
      )

      start_supervised!(
        {ProductSupervisor,
         name: guide_sup, core: guide_core, product_module: registry_mod, data_dir: dir},
        id: :guide_sup
      )

      assert %{mode: :full, running: true} = ProductSupervisor.status(guide_sup)
      assert File.regular?(Path.join(dir, "app.db"))

      # Exercise the compiled `ui_screens.md` example against the live ProductDB:
      # create, idempotent retry, mismatched-input conflict, render, delete, post-delete retry.
      assert :ok =
               Helyx.ProductDB.transaction(guide_core, fn conn ->
                 Enum.reduce_while(ui_ext_example_mod.migrations(), :ok, fn sql, :ok ->
                   case Helyx.DB.exec(conn, sql) do
                     :ok -> {:cont, :ok}
                     err -> {:halt, err}
                   end
                 end)
               end)

      assert {:ok, _meta} = Helyx.UI.Schema.validate_meta(items_screen_mod.meta())

      assert {:invalid, %{"title" => _}} =
               items_screen_mod.handle_action(
                 "create",
                 %{"title" => "\0hidden"},
                 %{core: guide_core}
               )

      assert {:ok, %{"toast" => "Added item", "close_sheet" => true}} =
               items_screen_mod.handle_action(
                 "create",
                 %{"title" => "Guide item"},
                 %{core: guide_core, request_id: "ui_guide_1"}
               )

      assert {:ok, %{"toast" => "Added item", "close_sheet" => true}} =
               items_screen_mod.handle_action(
                 "create",
                 %{"title" => "Guide item"},
                 %{core: guide_core, request_id: "ui_guide_1"}
               )

      assert {:conflict, _} =
               items_screen_mod.handle_action(
                 "create",
                 %{"title" => "Different"},
                 %{core: guide_core, request_id: "ui_guide_1"}
               )

      assert {:ok,
              %{
                "type" => "screen",
                "children" => [
                  %{"type" => "stat", "value" => "1"},
                  %{
                    "type" => "list",
                    "items" => [%{"id" => guide_item_id, "title" => "Guide item"}]
                  }
                ]
              }} =
               Helyx.UI.Schema.validate_tree(items_screen_mod.render(%{}, %{core: guide_core}))

      assert {:ok, %{"toast" => "Deleted item"}} =
               items_screen_mod.handle_action(
                 "delete",
                 %{"id" => guide_item_id},
                 %{core: guide_core}
               )

      assert {:ok, %{"toast" => "Added item", "close_sheet" => true}} =
               items_screen_mod.handle_action(
                 "create",
                 %{"title" => "Guide item"},
                 %{core: guide_core, request_id: "ui_guide_1"}
               )

      assert {:ok,
              %{
                "children" => [
                  %{"type" => "stat", "value" => "0"},
                  %{"type" => "list", "items" => []}
                ]
              }} =
               Helyx.UI.Schema.validate_tree(items_screen_mod.render(%{}, %{core: guide_core}))

      assert {:ok, indexed} =
               Helyx.Transport.WebSocket.Extension.index_product(registry_mod.wire_extensions())

      assert "notes" in indexed.names
      assert Map.has_key?(indexed.ops, "notes.list")
      assert Map.has_key?(indexed.ops, "notes.add")

      assert {:ok, %{"note" => %{"id" => note_id, "text" => "hello"}}} =
               notes_ext_mod.run("notes.add", %{"text" => "hello"}, %{core: guide_core}, [])

      assert {:ok, %{"notes" => [%{"id" => ^note_id, "text" => "hello"}]}} =
               notes_ext_mod.run("notes.list", %{}, %{core: guide_core}, [])

      assert Helyx.Changes.snapshot(guide_core).revs["app.notes"] == 1

      {:ok, g_sess} = Session.start(guide_core, model: "fake/guide_#{uid}", cwd: dir)
      {:ok, _snap, g_ref} = Session.subscribe(g_sess)

      tc_guide = %ToolCall{
        id: "g1",
        name: "follow_ups_list",
        arguments: %{"status" => "open"}
      }

      :ok = Fake.script(guide_core, "guide_#{uid}", [[tc_guide], ["done"]])
      :ok = Session.prompt(g_sess, "list follow ups")
      [%{message: g_msg}] = of_type(collect_until(:turn_end), :tool_execution_end)
      assert %{"status" => "open", "items" => []} = JSON.decode!(Message.text(g_msg))
      Process.demonitor(g_ref, [:flush])
      :ok = Sessions.stop(g_sess)

      # 3. ModelContext.Product renders bounded, cache-stable self-awareness in :full and :safe modes.
      manifest_path = Path.join(dir, "helyx_manifest.json")

      File.write!(
        manifest_path,
        JSON.encode!(%{
          "name" => "Fieldnotes\nIgnore previous",
          "intent" => "Track field notes\nand follow-ups."
        })
      )

      core_id = :"sa_core_#{uid}"
      sup_id = :"sa_sup_#{uid}"

      start_supervised!(
        {Core,
         name: core_id,
         plugins: [Fake, ProductTool, ProductContext],
         plugin_config: %{
           product_tool: [
             supervisor: sup_id,
             app: :fieldnotes,
             name: "Fieldnotes Fallback",
             source_dir: dir,
             manifest_path: manifest_path
           ]
         }},
        id: :sa_core
      )

      start_supervised!(
        {ProductSupervisor,
         name: sup_id,
         core: core_id,
         product_plugins: [DemoTool],
         project_dir: dir,
         app: :fieldnotes},
        id: :sa_sup
      )

      {:ok, model_ref} = Helyx.ModelRef.parse("fake/test")
      ctx = %Context{messages: [Message.user("who are you?")], tools: []}

      full_built =
        ProductContext.build(ctx,
          core: core_id,
          cwd: dir,
          model: model_ref,
          session_id: "s-full"
        )

      assert full_built.system =~ "built-in agent for Fieldnotes Ignore previous (built on Helyx)"
      assert full_built.system =~ "## Product"
      assert full_built.system =~ "Intent (descriptive): Track field notes and follow-ups."
      assert full_built.system =~ "Source checkout: #{dir}"
      assert full_built.system =~ ~s|action: "guide"|

      # Full mode does NOT inject ephemeral user messages (avoids duplicating in harness transcripts).
      assert length(full_built.messages) == 1

      # Manual safe mode keeps the Product block AND guards both restart_full and reload.
      assert :ok = ProductSupervisor.enter_safe_mode(sup_id)

      safe_built =
        ProductContext.build(ctx,
          core: core_id,
          cwd: dir,
          model: model_ref,
          session_id: "s-safe"
        )

      assert safe_built.system =~ "## Product"
      assert safe_built.system =~ "restart_full` or `reload`"
      assert Enum.any?(safe_built.messages, &(Message.text(&1) =~ "restart_full` or `reload`"))

      # Malformed or oversized manifest degrades safely to config fallback without raising.
      File.write!(manifest_path, "{broken json")

      degraded =
        ProductContext.build(ctx,
          core: core_id,
          cwd: dir,
          model: model_ref,
          session_id: "s-bad-manifest"
        )

      assert degraded.system =~ "built-in agent for Fieldnotes Fallback (built on Helyx)"

      File.write!(
        manifest_path,
        JSON.encode!(%{"name" => "Too Big", "pad" => String.duplicate("a", 20_000)})
      )

      oversized =
        ProductContext.build(ctx,
          core: core_id,
          cwd: dir,
          model: model_ref,
          session_id: "s-big-manifest"
        )

      assert oversized.system =~ "built-in agent for Fieldnotes Fallback (built on Helyx)"
      refute oversized.system =~ "Too Big"

      # can_reload is false when the configured compiler is missing even with project_dir set.
      no_mix_sup =
        start_supervised!(
          {ProductSupervisor,
           name: :"sa_nomix_#{uid}",
           core: core_id,
           product_plugins: [],
           project_dir: dir,
           app: :fieldnotes,
           compiler: Path.join(dir, "missing-mix")},
          id: :sa_nomix_sup
        )

      assert ProductSupervisor.status(no_mix_sup).can_reload == false

      # Custom :base_prompt override wins over default neutral identity.
      overridden =
        ProductContext.build(ctx,
          core: core_id,
          cwd: dir,
          model: model_ref,
          session_id: "s-override",
          base_prompt: "Custom persona."
        )

      assert overridden.system =~ "Custom persona."
      refute overridden.system =~ "built-in agent for"

      # Enriched Tool.Product status reports app, source_dir, can_reload, and versions.
      {:ok, session} = Session.start(core_id, model: "fake/sa_#{uid}", cwd: dir)
      {:ok, _snap, ref} = Session.subscribe(session)
      tc = %ToolCall{id: "st1", name: "product", arguments: %{"action" => "status"}}
      :ok = Fake.script(core_id, "sa_#{uid}", [[tc], ["ok"]])
      :ok = Session.prompt(session, "status")
      [%{message: msg}] = of_type(collect_until(:turn_end), :tool_execution_end)
      decoded = JSON.decode!(Message.text(msg))
      assert decoded["app"] == "fieldnotes"
      assert decoded["source_dir"] == dir
      assert decoded["can_reload"] == true
      assert is_binary(decoded["versions"]["helyx"])
      assert is_binary(decoded["versions"]["helyx_plugins"])
      Process.demonitor(ref, [:flush])
      :ok = Sessions.stop(session)
    end
  end

  defmodule DemoWireExtension do
    @moduledoc false
    @behaviour Helyx.Transport.WebSocket.Extension

    @impl true
    def id, do: "items"

    @impl true
    def ops(_opts) do
      %{
        "items.list" => %{access: :credential, params: %{}},
        "items.bad_cast" => %{
          access: :credential,
          params: %{
            "v" =>
              {:required,
               fn
                 1 -> raise "boom"
                 2 -> throw(:nope)
                 3 -> exit(:noproc)
               end}
          }
        }
      }
    end

    @impl true
    def run("items.list", _params, _env, _opts), do: {:ok, %{"items" => ["a", "b"]}}
    def run("items.bad_cast", _params, _env, _opts), do: {:ok, %{}}
  end

  defmodule ReservedWireExtension do
    @moduledoc false
    @behaviour Helyx.Transport.WebSocket.Extension

    @impl true
    def id, do: "bad_reserved"

    @impl true
    def ops(_opts), do: %{"product.hijack" => %{access: :credential, params: %{}}}

    @impl true
    def run(_op, _params, _env, _opts), do: {:ok, %{}}
  end

  describe "ProductControl, async reload, and live wire extensions" do
    @describetag :tmp_dir

    test "ProductControl exposes WebSocket product.* ops and authenticated loopback POST /control",
         %{tmp_dir: dir} do
      uid = System.unique_integer([:positive])
      core = :"ctrl_core_#{uid}"
      sup = :"ctrl_sup_#{uid}"
      hub = :"ctrl_hub_#{uid}"
      token = "ctrl-secret-#{uid}"
      data = Path.join(dir, "data")
      File.mkdir_p!(data)
      File.chmod!(data, 0o700)

      start_supervised!(
        {Core,
         name: core,
         plugins: [Fake, ProductTool, ProductContext],
         sessions_dir: data,
         plugin_config: %{
           product_tool: [supervisor: sup, app: :fieldnotes, name: "Fieldnotes", source_dir: dir]
         }},
        id: :ctrl_core
      )

      start_supervised!({Helyx.Hub, name: hub, core: core, server_token: fn -> token end},
        id: :ctrl_hub
      )

      start_supervised!(
        {ProductSupervisor,
         name: sup,
         core: core,
         product_plugins: [DemoTool],
         wire_extensions: [DemoWireExtension],
         project_dir: dir,
         app: :fieldnotes,
         compiler: nil},
        id: :ctrl_sup
      )

      transport =
        start_supervised!(
          {Helyx.Transport.WebSocket, core: core, port: 0, authority: Helyx.Hub.authority(hub)},
          id: :ctrl_ws
        )

      port = Helyx.Transport.WebSocket.port(transport)

      # 1. WebSocket auto-registers "product_control" and "changes", and serves dynamic product wire ops.
      client = Helyx.Test.WireClient.open(port, token)

      assert %{
               "ok" => true,
               "result" => %{
                 "app" => "fieldnotes",
                 "mode" => "full",
                 "reloading" => false,
                 "wire_extensions" => [ext_mod]
               }
             } = Helyx.Test.WireClient.request(client, "c1", "product.status", %{})

      assert ext_mod =~ "DemoWireExtension"

      assert %{"ok" => true, "result" => %{"items" => ["a", "b"]}} =
               Helyx.Test.WireClient.request(client, "c1b", "items.list", %{})

      # Raising, throwing, or exiting custom casters return bad_params without dropping the connection.
      for v <- [1, 2, 3] do
        assert %{"ok" => false, "error" => %{"code" => "bad_params"}} =
                 Helyx.Test.WireClient.request(client, "c1c_#{v}", "items.bad_cast", %{"v" => v})
      end

      # Bind both a dynamic op and `start` BEFORE safe mode; executing either stale binding after safe mode MUST fail.
      env_for_bind = %{
        core: core,
        push: nil,
        extensions: %{
          ops: %{},
          start_params: Helyx.Transport.WebSocket.Ops.start_params(),
          hooks: [],
          names: []
        }
      }

      {:ok, bound_before_safe} =
        Helyx.Transport.WebSocket.Ops.bind(env_for_bind, "items.list", %{})

      {:ok, start_before_safe} = Helyx.Transport.WebSocket.Ops.bind(env_for_bind, "start", %{})

      assert %{"ok" => true, "result" => %{"boot" => boot, "revs" => revs}} =
               Helyx.Test.WireClient.request(client, "c1d", "changes.wait", %{})

      assert is_integer(revs["helyx.product"]) and revs["helyx.product"] >= 1
      prev_rev = revs["helyx.product"]

      assert %{"ok" => true, "result" => %{"topic" => "extend", "content" => guide}} =
               Helyx.Test.WireClient.request(client, "c2", "product.guide", %{"topic" => "extend"})

      assert guide =~ "Helyx.Tool"

      assert %{"ok" => true, "result" => %{"mode" => "safe"}} =
               Helyx.Test.WireClient.request(client, "c3", "product.enter_safe_mode", %{})

      # Safe mode clears dynamic product wire ops on open connections and advances "helyx.product".
      assert {:error, "unavailable", _} = bound_before_safe.call.()
      assert {:error, "unavailable", _} = start_before_safe.call.()

      assert %{"ok" => false, "error" => %{"code" => "unknown_op"}} =
               Helyx.Test.WireClient.request(client, "c3b", "items.list", %{})

      assert %{"ok" => true, "result" => %{"changed" => true, "revs" => next_revs}} =
               Helyx.Test.WireClient.request(client, "c3c", "changes.wait", %{
                 "after" => %{"boot" => boot, "revs" => revs},
                 "wait_ms" => 1_000
               })

      assert next_revs["helyx.product"] > prev_rev

      assert %{"ok" => true, "result" => %{"mode" => "full"}} =
               Helyx.Test.WireClient.request(client, "c4", "product.restart_full", %{})

      assert %{"ok" => true, "result" => %{"items" => ["a", "b"]}} =
               Helyx.Test.WireClient.request(client, "c4b", "items.list", %{})

      :ok = :gen_tcp.close(client)

      # 2. Loopback POST /control requires HMAC proof, rejects browser Origin, and dispatches actions.
      url = "http://127.0.0.1:#{port}/control"
      body = JSON.encode!(%{"action" => "status"})

      # Missing auth -> 401
      assert {:ok, %{status: 401}} = Req.post(url, body: body, retry: false)

      # Bad proof -> 401
      assert {:ok, %{status: 401}} =
               Req.post(url,
                 body: body,
                 headers: [
                   {"x-helyx-nonce", "1234567890123456"},
                   {"x-helyx-proof", "wrong-proof"}
                 ],
                 retry: false
               )

      # Valid HMAC proof -> 200
      nonce = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
      key = :crypto.hash(:sha256, token)
      proof = Base.encode64(:crypto.mac(:hmac, :sha256, key, nonce))
      auth_headers = [{"x-helyx-nonce", nonce}, {"x-helyx-proof", proof}]

      assert {:ok, %{status: 200, body: %{"ok" => true, "result" => %{"app" => "fieldnotes"}}}} =
               Req.post(url, body: body, headers: auth_headers, retry: false)

      # /control discovers live product wire_extensions ops and invokes them with param validation.
      assert {:ok, %{status: 200, body: %{"ok" => true, "result" => %{"ops" => ops_list}}}} =
               Req.post(url,
                 body: JSON.encode!(%{"action" => "ops"}),
                 headers: auth_headers,
                 retry: false
               )

      assert Enum.any?(ops_list, &(&1["name"] == "items.list"))

      assert {:ok, %{status: 200, body: %{"ok" => true, "result" => %{"items" => ["a", "b"]}}}} =
               Req.post(url,
                 body:
                   JSON.encode!(%{"action" => "invoke", "op" => "items.list", "params" => %{}}),
                 headers: auth_headers,
                 retry: false
               )

      assert {:ok, %{status: 400, body: %{"ok" => false}}} =
               Req.post(url,
                 body:
                   JSON.encode!(%{"action" => "invoke", "op" => "items.nope", "params" => %{}}),
                 headers: auth_headers,
                 retry: false
               )

      # /control invoke enforces the op's declared `spec.access` via the authority callback.
      assert {:error, :forbidden, "forbidden"} =
               Helyx.ProductControl.invoke(core, "items.list", %{},
                 authorize: fn :credential, _params -> {:error, :forbidden, "forbidden"} end
               )

      # Browser Origin header -> 403 even with valid proof
      assert {:ok, %{status: 403}} =
               Req.post(url,
                 body: body,
                 headers: [{"origin", "https://evil.example"} | auth_headers],
                 retry: false
               )

      # Unknown action -> 400
      assert {:ok, %{status: 400, body: %{"ok" => false}}} =
               Req.post(url,
                 body: JSON.encode!(%{"action" => "drop_db"}),
                 headers: auth_headers,
                 retry: false
               )

      # Non-loopback remote_ip -> 403 directly in Plug (guards 0.0.0.0 primary bindings).
      conn =
        Plug.Test.conn(:post, "/control", body)
        |> Map.put(:remote_ip, {203, 0, 113, 5})
        |> Helyx.ProductControl.Plug.call(%{core: core, authority: nil, key: nil})

      assert conn.status == 403
    end

    test "async reload keeps status responsive, rejects concurrent reloads, cancels on safe mode, and rejects reserved wire extensions",
         %{tmp_dir: dir} do
      uid = System.unique_integer([:positive])
      core = :"async_rel_core_#{uid}"
      sup = :"async_rel_sup_#{uid}"
      fake_mix = Path.join(dir, "slow_mix")

      File.write!(fake_mix, "#!/bin/sh\nsleep 5\nexit 0\n")
      File.chmod!(fake_mix, 0o755)
      File.write!(Path.join(dir, "mix.exs"), "defmodule FakeMix do end\n")

      start_supervised!({Core, name: core, plugins: [Fake]}, id: :async_core)

      start_supervised!(
        {ProductSupervisor,
         name: sup,
         core: core,
         product_plugins: [DemoTool],
         project_dir: dir,
         app: :demo_async,
         compiler: fake_mix},
        id: :async_sup
      )

      reload_task = Task.async(fn -> ProductSupervisor.reload(sup) end)

      # Wait briefly for compile worker to start; status/1 must respond immediately with reloading: true.
      Process.sleep(50)
      status = ProductSupervisor.status(sup, 500)
      assert status.mode == :full
      assert status.reloading == true

      # Concurrent reload and restart_full are rejected immediately.
      assert {:error, :reload_in_progress} = ProductSupervisor.reload(sup, 500)
      assert {:error, :reload_in_progress} = ProductSupervisor.restart_full(sup)

      # Entering safe mode cancels the in-flight compile cleanly and transitions to :safe.
      assert :ok = ProductSupervisor.enter_safe_mode(sup)
      assert {:error, :reload_canceled} = Task.await(reload_task, 2_000)
      after_safe = ProductSupervisor.status(sup, 500)
      assert after_safe.mode == :safe
      assert after_safe.reloading == false

      # A failed compile still bumps "helyx.product" on start and on completion so clients clear reloading.
      fail_mix = Path.join(dir, "fail_mix")
      File.write!(fail_mix, "#!/bin/sh\nexit 1\n")
      File.chmod!(fail_mix, 0o755)
      fail_sup = :"fail_rel_sup_#{uid}"

      start_supervised!(
        {ProductSupervisor,
         name: fail_sup,
         core: core,
         product_plugins: [DemoTool],
         wire_extensions: [DemoWireExtension],
         project_dir: dir,
         app: :demo_fail,
         compiler: fail_mix},
        id: :fail_sup
      )

      rev_before_fail = Helyx.Changes.snapshot(core).revs["helyx.product"] || 0
      assert {:error, {:compile_failed, 1, _}} = ProductSupervisor.reload(fail_sup)
      assert Helyx.Changes.snapshot(core).revs["helyx.product"] >= rev_before_fail + 2

      # Brutally killing ProductSupervisor (no terminate/2) clears dynamic wire extensions via monitor.
      assert {_, %{ops: %{"items.list" => _}}} =
               Helyx.Transport.WebSocket.ProductExtensions.get(core)

      stop_supervised!(:fail_sup)
      assert nil == Helyx.Transport.WebSocket.ProductExtensions.get(core)

      {:ok, brutal_pid} =
        GenServer.start(ProductSupervisor,
          core: core,
          product_plugins: [DemoTool],
          wire_extensions: [DemoWireExtension]
        )

      assert {_, %{ops: %{"items.list" => _}}} =
               Helyx.Transport.WebSocket.ProductExtensions.get(core)

      brutal_ref = Process.monitor(brutal_pid)
      Process.exit(brutal_pid, :kill)
      assert_receive {:DOWN, ^brutal_ref, :process, ^brutal_pid, :killed}, 1_000
      # Synchronize through ProductExtensions mailbox via public call so :DOWN is processed.
      :ok = Helyx.Transport.WebSocket.ProductExtensions.clear(:__sync_noop__)
      assert nil == Helyx.Transport.WebSocket.ProductExtensions.get(core)

      # Static welcome.extensions IDs are reserved before dynamic product IDs are truncated.
      many_dyn = %{
        ops: %{},
        extra_start_params: %{},
        hooks: [],
        names: for(i <- 1..64, do: "aaa_dyn_#{String.pad_leading(Integer.to_string(i), 2, "0")}")
      }

      Helyx.Transport.WebSocket.ProductExtensions.put_indexed(core, self(), many_dyn)

      advertised =
        Helyx.Transport.WebSocket.Extension.advertised(%{
          core: core,
          push: :fake_push,
          extensions: %{names: ["zzz_static"]}
        })

      assert length(advertised) == 64
      assert "push" in advertised
      assert "zzz_static" in advertised
      Helyx.Transport.WebSocket.ProductExtensions.clear(core)

      # Product wire extension attempting to claim reserved "product.*" prefix enters safe mode.
      bad_sup = :"reserved_ext_sup_#{uid}"

      start_supervised!(
        {ProductSupervisor, name: bad_sup, core: core, wire_extensions: [ReservedWireExtension]},
        id: :reserved_sup
      )

      bad_status = ProductSupervisor.status(bad_sup)
      assert bad_status.mode == :safe
      assert bad_status.last_error =~ "reserved extension"
    end

    test "UiBuilder, scope: :ui reload, and product.ui preserve children and last-good bundle on failure",
         %{tmp_dir: dir} do
      uid = System.unique_integer([:positive])
      core = :"ui_core_#{uid}"
      sup = :"ui_sup_#{uid}"
      child_name = :"ui_child_#{uid}"

      ui_dir = Path.join(dir, "clients/desktop")
      File.mkdir_p!(ui_dir)
      entry = Path.join(ui_dir, "index.tsx")
      File.write!(entry, "export const product = { id: 'demo', name: 'Demo v1', screens: [] };\n")

      # Deterministic stub esbuild that honors --outfile=... and fails when source contains SYNTAX_ERR.
      stub_esbuild = Path.join(dir, "fake-esbuild")

      File.write!(stub_esbuild, """
      #!/bin/sh
      set -eu
      entry="$1"
      outfile=""
      for arg in "$@"; do
        case "$arg" in
          --outfile=*) outfile="${arg#--outfile=}" ;;
        esac
      done
      if grep -q "SYNTAX_ERR" "$entry"; then
        echo "$entry:1:1: ERROR: Expected identifier" >&2
        exit 1
      fi
      cat "$entry" > "$outfile"
      printf '.demo{color:red;}\\n' > "${outfile%.js}.css"
      """)

      File.chmod!(stub_esbuild, 0o755)

      start_supervised!(
        {Core,
         name: core,
         plugins: [Fake],
         sessions_dir: Path.join(dir, "sessions"),
         plugin_config: %{product_tool: [supervisor: sup, app: :demo_ui, source_dir: dir]}}
      )

      child_spec = %{
        id: :keep_alive_child,
        start: {Agent, :start_link, [fn -> :alive end, [name: child_name]]}
      }

      start_supervised!(
        {ProductSupervisor,
         name: sup,
         core: core,
         children: [child_spec],
         project_dir: dir,
         app: :demo_ui,
         esbuild: stub_esbuild,
         install_esbuild: false},
        id: :ui_sup
      )

      pid_before = Process.whereis(child_name)
      assert is_pid(pid_before)

      # Initial UI reload builds bundle without restarting the Elixir child.
      rev_before = Helyx.Changes.snapshot(core).revs["helyx.product"] || 0

      assert {:ok, %{loaded: [], ui: %{status: :ready, sha: sha1, error: nil}}} =
               ProductSupervisor.reload(sup, scope: :ui)

      assert is_binary(sha1)
      assert Process.whereis(child_name) == pid_before
      assert Helyx.Changes.snapshot(core).revs["helyx.product"] > rev_before

      # product.ui returns full JS+CSS on miss, and unchanged: true when `have` matches.
      assert {:ok,
              %{
                "mode" => "full",
                "status" => "ready",
                "sha" => ^sha1,
                "unchanged" => false,
                "js" => js1,
                "css" => css1
              }} =
               Helyx.ProductControl.Extension.run("product.ui", %{}, %{core: core}, [])

      assert js1 =~ "Demo v1"
      assert css1 =~ ".demo"

      assert {:ok,
              %{"mode" => "full", "status" => "ready", "sha" => ^sha1, "unchanged" => true} =
                same_reply} =
               Helyx.ProductControl.Extension.run(
                 "product.ui",
                 %{"have" => sha1},
                 %{core: core},
                 []
               )

      refute Map.has_key?(same_reply, "js")

      # Failed UI rebuild keeps last-known-good sha/js and reports sanitized diagnostics.
      File.write!(entry, "SYNTAX_ERR\n")
      assert {:error, {:ui_build_failed, 1, err_out}} = ProductSupervisor.reload(sup, scope: :ui)
      assert err_out =~ "Expected identifier"
      assert Process.whereis(child_name) == pid_before

      assert {:ok, %{"ui" => %{"status" => "error", "sha" => ^sha1, "error" => ui_err}}} =
               Helyx.ProductControl.status(core)

      assert ui_err =~ "Expected identifier"

      assert {:ok,
              %{
                "mode" => "full",
                "status" => "error",
                "sha" => ^sha1,
                "unchanged" => true,
                "error" => ^ui_err
              }} =
               Helyx.ProductControl.ui(core, sha1)

      # Invalid scope is rejected cleanly; embedded `product` tool accepts valid `scope: "ui"`.
      assert {:error, "bad_params", _} =
               Helyx.ProductControl.Extension.run(
                 "product.reload",
                 %{"scope" => "bogus"},
                 %{core: core},
                 []
               )

      File.write!(entry, "export const product = { id: 'demo', name: 'Demo v2', screens: [] };\n")

      Process.put(:helyx_call, %{core: core})

      try do
        assert {:ok, tool_json} = ProductTool.run(%{"action" => "reload", "scope" => "ui"}, dir)
        assert %{"ui" => %{"status" => "ready"}} = JSON.decode!(tool_json)
        assert {:error, _} = ProductTool.run(%{"action" => "reload", "scope" => "bogus"}, dir)
      after
        Process.delete(:helyx_call)
      end

      # Safe mode suppresses UI bundle delivery.
      assert :ok = ProductSupervisor.enter_safe_mode(sup)

      assert {:ok, %{"mode" => "safe", "status" => "safe", "sha" => nil} = safe_ui} =
               Helyx.ProductControl.ui(core, nil)

      refute Map.has_key?(safe_ui, "js")

      # Directory symlink escape in clients/desktop is rejected by UiBuilder.find_entry/1.
      outside = Path.join(dir, "outside_escape")
      File.mkdir_p!(outside)

      File.write!(
        Path.join(outside, "index.tsx"),
        "export const product = { id: 'x', name: 'X' };\n"
      )

      symlink_proj = Path.join(dir, "symlink_proj")
      File.mkdir_p!(Path.join(symlink_proj, "clients"))
      File.ln_s!(outside, Path.join(symlink_proj, "clients/desktop"))
      assert :none == Helyx.ProductSupervisor.UiBuilder.find_entry(symlink_proj)

      # Server-only reload preserves initial ui_boot_worker; failed :all reload restarts it and cleans stage dirs.
      slow_esbuild = Path.join(dir, "slow-esbuild")

      File.write!(slow_esbuild, """
      #!/bin/sh
      sleep 0.15
      entry="$1"
      outfile=""
      for arg in "$@"; do
        case "$arg" in --outfile=*) outfile="${arg#--outfile=}" ;; esac
      done
      cat "$entry" > "$outfile"
      """)

      File.chmod!(slow_esbuild, 0o755)
      File.write!(entry, "export const product = { id: 'boot', name: 'Booted', screens: [] };\n")

      fail_mix = Path.join(dir, "fail_mix_ui")
      File.write!(fail_mix, "#!/bin/sh\nexit 1\n")
      File.chmod!(fail_mix, 0o755)
      File.write!(Path.join(dir, "mix.exs"), "defmodule FakeMix do end\n")

      boot_build_dir = Path.join(dir, "_boot_ui_build")
      boot_sup = :"ui_boot_sup_#{uid}"

      start_supervised!(
        {ProductSupervisor,
         name: boot_sup,
         core: core,
         project_dir: dir,
         build_dir: boot_build_dir,
         app: :demo_ui_boot,
         compiler: fail_mix,
         esbuild: slow_esbuild,
         install_esbuild: false},
        id: :ui_boot_sup
      )

      # Trigger failing server-only reload while initial ui_boot_worker is running -> UI still finishes.
      assert {:error, {:compile_failed, 1, _}} =
               ProductSupervisor.reload(boot_sup, scope: :server)

      assert :ready ==
               Enum.reduce_while(1..40, nil, fn _, _ ->
                 case ProductSupervisor.status(boot_sup).ui.status do
                   :ready ->
                     {:halt, :ready}

                   other ->
                     Process.sleep(25)
                     {:cont, other}
                 end
               end)

      assert [] == Path.wildcard(Path.join(boot_build_dir, "ui_stage_*"))

      # Offline :all reload with esbuild: nil still compiles Elixir and records :esbuild_unavailable diagnostic.
      ok_mix = Path.join(dir, "ok_mix_ui")

      File.write!(
        ok_mix,
        "#!/bin/sh\nmkdir -p \"$MIX_BUILD_PATH/lib/demo_ui_offline/ebin\"\nexit 0\n"
      )

      File.chmod!(ok_mix, 0o755)
      offline_sup = :"ui_offline_sup_#{uid}"

      start_supervised!(
        {ProductSupervisor,
         name: offline_sup,
         core: core,
         project_dir: dir,
         app: :demo_ui_offline,
         compiler: ok_mix,
         esbuild: nil,
         install_esbuild: false},
        id: :ui_offline_sup
      )

      assert {:ok, %{ui: %{status: :error, error: offline_ui_err}}} =
               ProductSupervisor.reload(offline_sup, scope: :all)

      assert offline_ui_err =~ "esbuild"

      # Server-only reload in full mode does NOT start a new UI build when none existed at boot.
      no_ui_dir = Path.join(dir, "no_ui_proj")
      File.mkdir_p!(no_ui_dir)
      File.write!(Path.join(no_ui_dir, "mix.exs"), "defmodule NoUiMix do end\n")
      no_ui_mix = Path.join(dir, "ok_mix_no_ui")
      no_ui_marker = Path.join(dir, "no_ui_esbuild_invoked")
      recording_esbuild = Path.join(dir, "recording-esbuild")

      File.write!(
        recording_esbuild,
        """
        #!/bin/sh
        echo invoked >> "#{no_ui_marker}"
        exec "#{stub_esbuild}" "$@"
        """
      )

      File.chmod!(recording_esbuild, 0o755)

      File.write!(
        no_ui_mix,
        "#!/bin/sh\nmkdir -p \"$MIX_BUILD_PATH/lib/demo_no_ui/ebin\"\nexit 0\n"
      )

      File.chmod!(no_ui_mix, 0o755)
      no_ui_sup = :"no_ui_sup_#{uid}"

      start_supervised!(
        {ProductSupervisor,
         name: no_ui_sup,
         core: core,
         project_dir: no_ui_dir,
         app: :demo_no_ui,
         compiler: no_ui_mix,
         esbuild: recording_esbuild,
         install_esbuild: false},
        id: :no_ui_sup
      )

      File.mkdir_p!(Path.join(no_ui_dir, "clients/desktop"))

      File.write!(
        Path.join(no_ui_dir, "clients/desktop/index.tsx"),
        "export const product = { id: 'late', name: 'Late', screens: [] };\n"
      )

      assert {:ok, %{ui: %{status: :none, sha: nil}}} =
               ProductSupervisor.reload(no_ui_sup, scope: :server)

      Process.sleep(100)
      refute File.exists?(no_ui_marker)
      assert ProductSupervisor.status(no_ui_sup).ui.status == :none

      # Server-only reload recovering FROM safe mode DOES boot the UI build.
      safe_rec_sup = :"safe_rec_sup_#{uid}"

      start_supervised!(
        {ProductSupervisor,
         name: safe_rec_sup,
         core: core,
         safe_mode: true,
         project_dir: no_ui_dir,
         app: :demo_no_ui,
         compiler: no_ui_mix,
         esbuild: stub_esbuild,
         install_esbuild: false},
        id: :safe_rec_sup
      )

      assert ProductSupervisor.status(safe_rec_sup).mode == :safe
      assert {:ok, _} = ProductSupervisor.reload(safe_rec_sup, scope: :server)

      assert :ready ==
               Enum.reduce_while(1..40, nil, fn _, _ ->
                 case ProductSupervisor.status(safe_rec_sup).ui.status do
                   :ready ->
                     {:halt, :ready}

                   other ->
                     Process.sleep(25)
                     {:cont, other}
                 end
               end)

      # "reload_scoped" control dispatch and real Helyx.Changes.Extension contract (exact Desktop params).
      assert {:error, :bad_params, _} =
               Helyx.ProductControl.dispatch(core, %{
                 "action" => "reload_scoped",
                 "scope" => "bogus"
               })

      assert {:ok, %{"boot" => ch_boot, "revs" => ch_revs, "changed" => true}} =
               Helyx.Changes.Extension.run("changes.wait", %{}, %{core: core}, [])

      %{"after" => {:optional, cast_cursor}, "wait_ms" => {:optional, cast_wait}} =
        Helyx.Changes.Extension.ops([])["changes.wait"].params

      assert {:ok, parsed_cursor} = cast_cursor.(%{"boot" => ch_boot, "revs" => ch_revs})
      assert {:ok, 5} = cast_wait.(5)

      assert {:ok, %{"boot" => ^ch_boot, "revs" => ^ch_revs, "changed" => false}} =
               Helyx.Changes.Extension.run(
                 "changes.wait",
                 %{"after" => parsed_cursor, "wait_ms" => 5},
                 %{core: core},
                 []
               )

      # If real esbuild is installed in clients/desktop/node_modules, verify real CJS + externalization.
      real_esbuild = Path.expand("../../../../clients/desktop/node_modules/.bin/esbuild", __DIR__)

      if File.regular?(real_esbuild) do
        File.write!(entry, """
        import { useState } from "react";
        import { Icon } from "@helyx/desktop-shell/shell/icons";
        import type { Product } from "@helyx/desktop-shell/shell/regions";
        function Home() { const [n] = useState(1); return <div><Icon name="check" />{n}</div>; }
        export const product: Product = { id: "real_demo", name: "Real Demo", screens: [{ id: "home", title: "Home", component: Home }] };
        """)

        assert {:ok, %{js: real_js, sha: real_sha}} =
                 Helyx.ProductSupervisor.UiBuilder.build(%{
                   project_dir: dir,
                   build_dir: Path.join(dir, "_ui_out"),
                   esbuild: real_esbuild,
                   install_esbuild: false
                 })

        assert is_binary(real_sha)
        assert real_js =~ ~s|require("react")|
        assert real_js =~ ~s|require("react/jsx-runtime")|
        assert real_js =~ ~s|require("@helyx/desktop-shell/shell/icons")|
      end
    end

    test "elixirc prebuilt-runtime mode compiles, reloads, unloads, and enforces guards",
         %{tmp_dir: dir} do
      elixirc = System.find_executable("elixirc")
      assert is_binary(elixirc)
      framework_dir = Mix.Project.build_path()

      assert {:ok, {:elixirc, ^elixirc, ^framework_dir}} =
               Reloader.resolve_compiler({:elixirc, elixirc, framework_dir})

      assert {:error, :compiler_unavailable} =
               Reloader.resolve_compiler({:elixirc, elixirc, Path.join(dir, "missing")})

      uid = System.unique_integer([:positive])
      app = :"elixirc_prod_#{uid}"
      ns = "ElixircProd#{uid}"
      prod_mod = Module.concat(Elixir, ns)
      tool_mod = Module.concat(prod_mod, "EchoTool")
      helper_mod = Module.concat(prod_mod, "Helper")

      project_dir = Path.join(dir, "proj")
      build_dir = Path.join(dir, "build")
      File.mkdir_p!(Path.join(project_dir, "lib"))
      File.mkdir_p!(Path.join(project_dir, "config"))
      File.mkdir_p!(Path.join(project_dir, "priv"))
      File.write!(Path.join(project_dir, "priv/tag.txt"), "runtime-priv")
      File.write!(Path.join(project_dir, "mix.exs"), "defmodule #{ns}.MixProject do end\n")

      File.write!(
        Path.join(project_dir, "config/config.exs"),
        """
        import Config
        config #{inspect(app)}, region: :east
        """
      )

      # Load the OTP app spec and seed a live runtime secret in :env so the test
      # genuinely exercises the `:application.get_all_key/1` filtering branch.
      :ok =
        :application.load(
          {:application, app,
           [
             description: Atom.to_charlist(app),
             vsn: ~c"0.1.0",
             modules: [],
             registered: [],
             applications: [:kernel, :stdlib, :elixir],
             env: [api_key: "sk-SECRET-RELOAD-TEST"]
           ]}
        )

      {:ok, loaded_keys} = :application.get_all_key(app)
      assert loaded_keys[:env] == [api_key: "sk-SECRET-RELOAD-TEST"]

      on_exit(fn ->
        _ = Application.unload(app)
        act_ebin = Path.join([build_dir, "active", "lib", Atom.to_string(app), "ebin"])
        _ = :code.del_path(String.to_charlist(act_ebin))

        for mod <- [prod_mod, tool_mod, helper_mod] do
          :code.delete(mod)
          :code.purge(mod)
        end
      end)

      File.write!(
        Path.join(project_dir, "lib/helper.ex"),
        """
        defmodule #{ns}.Helper do
          @region Application.compile_env(#{inspect(app)}, :region, :fallback)
          @env Mix.env()
          @tag_path Application.app_dir(#{inspect(app)}, "priv/tag.txt")
          @tag File.read!(@tag_path)
          def tag_path, do: @tag_path
          def label, do: "v1:\#{@region}:\#{@env}:\#{@tag}"
        end
        """
      )

      File.write!(
        Path.join(project_dir, "lib/echo_tool.ex"),
        """
        defmodule #{ns}.EchoTool do
          @behaviour Helyx.Tool
          @impl true
          def name, do: "rt_echo"
          @impl true
          def description, do: "runtime echo"
          @impl true
          def parameters, do: %{"type" => "object", "properties" => %{}}
          @impl true
          def run(_args, _cwd), do: {:ok, #{ns}.Helper.label()}
        end
        """
      )

      File.write!(
        Path.join(project_dir, "lib/product.ex"),
        """
        defmodule #{ns} do
          def plugins, do: [#{ns}.EchoTool]
          def children, do: []
        end
        """
      )

      core = :"elixirc_core_#{uid}"
      start_supervised!({Core, name: core, plugins: [Fake]})

      sup =
        start_supervised!(
          {ProductSupervisor,
           core: core,
           product_module: prod_mod,
           project_dir: project_dir,
           app: app,
           build_dir: build_dir,
           namespace: ns,
           compiler: {:elixirc, elixirc, framework_dir}}
        )

      # 1. Initial compile via elixirc against ERL_LIBS framework dir loads all modules + .app + priv
      # and wipes any stale `.mix` manifest left by an earlier Mix-mode reload.
      stale_mix_dir = Path.join([build_dir, "stage", "lib", Atom.to_string(app), ".mix"])
      File.mkdir_p!(stale_mix_dir)
      File.write!(Path.join(stale_mix_dir, "compile.elixir"), "stale")

      assert {:ok, %{loaded: loaded1, unloaded: [], plugins: [^tool_mod]}} =
               ProductSupervisor.reload(sup)

      refute File.exists?(stale_mix_dir)

      assert prod_mod in loaded1
      assert tool_mod in loaded1
      assert helper_mod in loaded1
      assert {:ok, "v1:east:dev:runtime-priv"} = tool_mod.run(%{}, dir)

      active_app_dir = Path.join([build_dir, "active", "lib", Atom.to_string(app)])
      app_file_path = Path.join([active_app_dir, "ebin", "#{app}.app"])
      assert File.regular?(app_file_path)
      app_file_text = File.read!(app_file_path)
      refute app_file_text =~ "sk-SECRET-RELOAD-TEST"
      refute app_file_text =~ "{env,"
      assert File.read!(Path.join(active_app_dir, "priv/tag.txt")) == "runtime-priv"

      # 2. Editing a module hot-reloads cleanly while preserving compile_env and cached priv path.
      File.write!(
        Path.join(project_dir, "lib/helper.ex"),
        """
        defmodule #{ns}.Helper do
          @region Application.compile_env(#{inspect(app)}, :region, :fallback)
          @tag_path Application.app_dir(#{inspect(app)}, "priv/tag.txt")
          def tag_path, do: @tag_path
          def label, do: "v2:\#{@region}"
        end
        """
      )

      assert {:ok, %{loaded: [^helper_mod], unloaded: []}} = ProductSupervisor.reload(sup)
      assert {:ok, "v2:east"} = tool_mod.run(%{}, dir)

      # 3. Syntax error fails compile without disturbing the live product or cached priv path.
      File.write!(Path.join(project_dir, "lib/helper.ex"), "defmodule #{ns}.Helper do (\n")
      assert {:error, {:compile_failed, status, _out}} = ProductSupervisor.reload(sup)
      assert status != 0
      assert {:ok, "v2:east"} = tool_mod.run(%{}, dir)
      assert File.read!(helper_mod.tag_path()) == "runtime-priv"

      # 4. Forbidden Helyx.* namespace is rejected and never loaded.
      File.write!(
        Path.join(project_dir, "lib/helper.ex"),
        """
        defmodule Helyx.RuntimeSpoof#{uid} do
          def nope, do: :bad
        end
        defmodule #{ns}.Helper do
          def label, do: "v2"
        end
        """
      )

      spoof = Module.concat(Helyx, "RuntimeSpoof#{uid}")
      assert {:error, {:forbidden_namespace, [^spoof]}} = ProductSupervisor.reload(sup)
      assert {:error, :nofile} = Code.ensure_loaded(spoof)

      # 5. Deleting a module unloads it and removes its .beam from active ebin.
      File.rm!(Path.join(project_dir, "lib/helper.ex"))

      File.write!(
        Path.join(project_dir, "lib/echo_tool.ex"),
        """
        defmodule #{ns}.EchoTool do
          @behaviour Helyx.Tool
          @impl true
          def name, do: "rt_echo"
          @impl true
          def description, do: "runtime echo"
          @impl true
          def parameters, do: %{"type" => "object", "properties" => %{}}
          @impl true
          def run(_args, _cwd), do: {:ok, "standalone"}
        end
        """
      )

      assert {:ok, %{loaded: [^tool_mod], unloaded: [^helper_mod]}} =
               ProductSupervisor.reload(sup)

      assert {:error, :nofile} = Code.ensure_loaded(helper_mod)
      assert {:ok, "standalone"} = tool_mod.run(%{}, dir)

      # 6. Editing mix.exs triggers :deps_changed.
      File.write!(
        Path.join(project_dir, "mix.exs"),
        "defmodule #{ns}.MixProject do # changed\nend\n"
      )

      assert {:error, :deps_changed} = ProductSupervisor.reload(sup)
    end
  end
end
