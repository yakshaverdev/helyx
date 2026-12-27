defmodule Helyx.Hook.NotifyTest do
  # The notify webhook and push alerts: body bounds, headers, event filter,
  # config checks, and hook return values via Req.Test stubs (async-safe).
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Helyx.Hook.Notify

  @input %{session_id: "s1", turn_id: "t1", tool: "bash", cwd: "/r"}

  defp env(extra) do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:posted, conn.method, conn.req_headers, JSON.decode!(body)})
      Req.Test.json(conn, %{})
    end)

    base = [url: "https://ntfy.example/helyx", req_options: [plug: {Req.Test, __MODULE__}]]
    Keyword.merge(base, extra)
  end

  test "posts bounded body with headers, honors event filter, and hooks never alter flow" do
    env = env(headers: [{"authorization", "Bearer k"}])
    long = String.duplicate("é", 1_000)
    assert {:ok, _pid} = Notify.notify(:tool_error, @input, "bash failed: " <> long, env)
    assert_receive {:posted, "POST", headers, body}
    assert {"authorization", "Bearer k"} in headers

    assert %{"event" => "tool_error", "session_id" => "s1", "turn_id" => "t1", "tool" => "bash"} =
             body

    text = body["text"]
    assert byte_size(text) <= 1_024 and String.starts_with?(text, "bash failed: é")
    refute Map.has_key?(body, "cwd")

    # Events outside the configured filter post nothing.
    filtered = env(events: [:turn_end])
    assert Notify.notify(:ask, @input, "asked", filtered) == :skip
    assert {:ok, _pid} = Notify.notify(:turn_end, @input, "the turn ended: done", filtered)
    assert_receive {:posted, "POST", _headers, %{"event" => "turn_end"}}
    refute_received {:posted, _, _, _}

    # Hook points never block, decide, or alter a tool call or turn.
    question = Map.put(@input, :tool, "question")
    assert Notify.before_tool(Map.put(question, :arguments, %{"questions" => []})) == :pass
    assert Notify.before_tool(Map.put(@input, :arguments, %{})) == :pass
    assert Notify.after_tool(Map.put(@input, :result, {:error, "boom"})) == :keep
    assert Notify.after_tool(Map.put(@input, :result, {:ok, "fine"})) == :keep
    assert Notify.before_settle(Map.put(@input, :stop_reason, :done)) == :settle
    assert Notify.limit(:before_tool) == 1_000
  end

  test "skips missing or invalid config with warning and warns on failed webhooks" do
    assert Notify.notify(:turn_end, @input, "x", nil) == :skip

    for {bad_env, key} <- [
          {[url: "ftp://host/x"], ":url"},
          {[url: "https://"], ":url"},
          {[url: "https://h/x", headers: [{"a", 1}]], ":headers"},
          {[url: "https://h/x", events: [:other]], ":events"},
          {[url: "https://h/x", nope: 1], ":notify_hook"},
          {[headers: []], ":url"},
          {[url: "https://h/x", push: "name"], ":push"},
          {%{url: "https://h/x"}, ":notify_hook"}
        ] do
      log = capture_log(fn -> assert Notify.notify(:turn_end, @input, "x", bad_env) == :skip end)
      assert log =~ "the config :notify_hook is invalid at #{key}"
    end

    # A failed webhook logs a warning inside its own task without crashing callers.
    Req.Test.stub(__MODULE__, &Plug.Conn.send_resp(&1, 500, "down"))
    webhook_env = [url: "https://h/x", req_options: [plug: {Req.Test, __MODULE__}]]

    log =
      capture_log(fn ->
        {:ok, pid} = Notify.notify(:turn_end, @input, "x", webhook_env)
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      end)

    assert log =~ "the notify webhook answered 500"
  end

  @tag :tmp_dir
  test "pushes ask and turn_end alerts, skips non-push/filtered events, and warns if down",
       %{test: test_name, tmp_dir: dir} do
    test = self()
    stub = {__MODULE__, test_name}

    Req.Test.stub(stub, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:pushed, JSON.decode!(body)})
      Req.Test.json(conn, %{"data" => [%{"status" => "ok"}]})
    end)

    push = start_supervised!({Helyx.Push, dir: dir, req_options: [plug: {Req.Test, stub}]})
    Req.Test.allow(stub, self(), push)
    :ok = Helyx.Push.register(push, "phone", "ExponentPushToken[abc]")

    q_args = %{"questions" => [%{"question" => "Ship it?"}]}
    call = Map.merge(@input, %{tool: "question", arguments: q_args})
    assert Notify.notify(:ask, call, "the user is asked: Ship it?", push: push) == :pushed
    assert_receive {:pushed, [ask_msg]}

    assert %{
             "title" => "Needs you",
             "body" => "Ship it?",
             "categoryId" => "ask",
             "data" => %{"kind" => "ask", "session_id" => "s1", "url" => "helyx://thread/s1"}
           } = ask_msg

    # Turn end pushes alongside a configured webhook.
    settle = Map.put(@input, :stop_reason, :done)
    assert {:ok, _pid} = Notify.notify(:turn_end, settle, "the turn ended: done", env(push: push))
    assert_receive {:posted, "POST", _headers, %{"event" => "turn_end"}}
    assert_receive {:pushed, [turn_msg]}

    assert %{"title" => "r · done", "body" => "The turn ended: done.", "categoryId" => "turn"} =
             turn_msg

    assert turn_msg["data"]["kind"] == "turn_end"

    # Tool errors and filtered events push nothing (fresh session_id avoids push cooldown).
    filtered_ask = %{@input | session_id: "s-filtered"}
    assert Notify.notify(:tool_error, filtered_ask, "bash failed", push: push) == :skip
    assert Notify.notify(:ask, filtered_ask, "asked", push: push, events: [:turn_end]) == :skip
    refute_receive {:pushed, _}, 50
    down = [push: :no_such_push_server]
    log = capture_log(fn -> assert Notify.notify(:ask, @input, "asked", down) == :pushed end)
    assert log =~ "the push server :no_such_push_server is not available"

    down_via = [push: {:via, Registry, {:no_such_push_registry, :push}}]

    via_log =
      capture_log(fn -> assert Notify.notify(:ask, @input, "asked", down_via) == :pushed end)

    assert via_log =~ "is not available"
  end

  defmodule ApprovalProbeProvider do
    @moduledoc false
    @behaviour Helyx.Provider

    @impl true
    def id, do: "probe"

    @impl true
    def init(model, _cwd, _opts), do: {:ok, %{model: model}}

    @impl true
    def request({:turn, turn_id, _ctx}, from, %{model: "hang"} = state) do
      {:ok, [{:reply, from, :ok}, {:event, turn_id, :turn_start}], state}
    end

    def request({:turn, turn_id, _ctx}, from, state) do
      call = %Helyx.Message.ToolCall{id: "c1", name: "Bash", arguments: %{"command" => "id"}}

      {:ok,
       [
         {:reply, from, :ok},
         {:event, turn_id, {:tool_call, call}},
         {:event, turn_id, {:approval, "a1", "c1"}}
       ], state}
    end

    def request({:approval, turn_id, "a1", decision}, from, state) do
      {:ok,
       [
         {:reply, from, :ok},
         {:event, turn_id, {:text_delta, inspect(decision)}},
         {:event, turn_id, {:done, %{stop_reason: :end_turn, usage: nil}}}
       ], state}
    end

    def request({:interrupt, _turn_id}, from, state), do: {:ok, [{:reply, from, :ok}], state}
    def request(:close, from, state), do: {:stop, :normal, [{:reply, from, :ok}], state}
    def request(_other, from, state), do: {:ok, [{:reply, from, :unsupported}], state}

    @impl true
    def info(_msg, state), do: {:ok, [], state}
  end

  @tag :tmp_dir
  test "watcher alerts on failed turns, does not duplicate done turns, and never approves provider native tools",
       %{test: test_name, tmp_dir: dir} do
    test = self()
    uid = System.unique_integer([:positive])
    push_stub = {__MODULE__, :push, test_name}

    Req.Test.stub(push_stub, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:pushed_live, JSON.decode!(body)})
      Req.Test.json(conn, %{"data" => [%{"status" => "ok"}]})
    end)

    hook_plug = fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:posted_live, JSON.decode!(body)})
      Req.Test.json(conn, %{})
    end

    push =
      start_supervised!(
        {Helyx.Push, dir: Path.join(dir, "push"), req_options: [plug: {Req.Test, push_stub}]}
      )

    Req.Test.allow(push_stub, self(), push)
    :ok = Helyx.Push.register(push, "phone", "ExponentPushToken[err123]")

    core = :"notify_watcher_core_#{uid}"
    work_dir = Path.join(dir, "myproj")
    File.mkdir_p!(work_dir)

    notify_cfg = [
      url: "https://ntfy.example/live",
      push: push,
      req_options: [plug: hook_plug]
    ]

    start_supervised!(
      {Helyx.Core,
       name: core,
       plugins: [Helyx.Provider.Fake, ApprovalProbeProvider, Notify],
       plugin_config: %{notify_hook: notify_cfg}},
      id: :notify_core
    )

    # 1. Failed turn triggers both webhook and push alert via Watcher (before_settle never ran).
    {:ok, err_session} = Helyx.Session.start(core, model: "fake/missing_script", cwd: work_dir)
    {:ok, _, _} = Helyx.Session.subscribe(err_session)
    :ok = Helyx.Session.prompt(err_session, "boom")
    assert_receive {:helyx_event, %Helyx.Event{type: :turn_end, data: %{outcome: :error}}}, 5_000

    assert_receive {:posted_live,
                    %{"event" => "turn_end", "text" => err_text, "session_id" => err_sid}},
                   5_000

    assert err_sid == err_session.id
    assert err_text =~ "the turn failed:"

    assert_receive {:pushed_live,
                    [
                      %{
                        "title" => "myproj · error",
                        "body" => "The turn stopped with an error.",
                        "data" => %{"kind" => "turn_end", "session_id" => ^err_sid}
                      }
                    ]},
                   5_000

    # 2. Normal done turn notifies exactly once (via before_settle, not duplicated by Watcher).
    {:ok, ok_session} = Helyx.Session.start(core, model: "fake/echo", cwd: work_dir)
    {:ok, _, _} = Helyx.Session.subscribe(ok_session)
    :ok = Helyx.Session.prompt(ok_session, "hello")
    assert_receive {:helyx_event, %Helyx.Event{type: :turn_end, data: %{outcome: :done}}}, 5_000

    assert_receive {:posted_live, %{"event" => "turn_end", "session_id" => ok_sid}}, 5_000
    assert ok_sid == ok_session.id
    assert_receive {:pushed_live, [%{"title" => "myproj · end_turn"}]}, 5_000
    refute_receive {:posted_live, %{"session_id" => ^ok_sid}}, 100
    refute_receive {:pushed_live, [%{"data" => %{"session_id" => ^ok_sid}}]}, 100

    # 3. Aborted turns stay quiet (no webhook, no push alert).
    {:ok, abort_session} = Helyx.Session.start(core, model: "probe/hang", cwd: work_dir)
    abort_sid = abort_session.id
    {:ok, _, _} = Helyx.Session.subscribe(abort_session)
    :ok = Helyx.Session.prompt(abort_session, "wait")
    assert_receive {:helyx_event, %Helyx.Event{session_id: ^abort_sid, type: :turn_start}}, 5_000
    :ok = Helyx.Session.abort(abort_session)

    assert_receive {:helyx_event,
                    %Helyx.Event{
                      session_id: ^abort_sid,
                      type: :turn_end,
                      data: %{outcome: :aborted}
                    }},
                   5_000

    refute_receive {:posted_live, %{"session_id" => ^abort_sid}}, 100
    refute_receive {:pushed_live, [%{"data" => %{"session_id" => ^abort_sid}}]}, 100

    # 4. Feed registry outage does not crash Core; Watcher re-watches and still alerts afterward.
    core_pid = Process.whereis(core)
    feed_reg = Helyx.Core.feed_registry(core)
    :ok = Supervisor.terminate_child(core, feed_reg)
    Process.sleep(100)
    assert Process.alive?(core_pid)
    {:ok, _} = Supervisor.restart_child(core, feed_reg)
    Process.sleep(100)

    {:ok, err_session2} = Helyx.Session.start(core, model: "fake/missing_script", cwd: work_dir)
    err_sid2 = err_session2.id
    {:ok, _, _} = Helyx.Session.subscribe(err_session2)
    :ok = Helyx.Session.prompt(err_session2, "boom again")

    assert_receive {:helyx_event,
                    %Helyx.Event{session_id: ^err_sid2, type: :turn_end, data: %{outcome: :error}}},
                   5_000

    assert_receive {:posted_live, %{"event" => "turn_end", "session_id" => ^err_sid2}}, 5_000

    # 5. With Notify as the only before_tool hook, a provider native approval MUST be denied.
    {:ok, probe_session} = Helyx.Session.start(core, model: "probe/default", cwd: work_dir)
    probe_sid = probe_session.id
    {:ok, _, _} = Helyx.Session.subscribe(probe_session)
    :ok = Helyx.Session.prompt(probe_session, "run native tool")

    assert_receive {:helyx_event,
                    %Helyx.Event{
                      session_id: ^probe_sid,
                      type: :message_end,
                      data: %{message: %Helyx.Message{role: :assistant} = msg}
                    }},
                   5_000

    assert Helyx.Message.text(msg) =~ ":deny"
    assert Helyx.Message.text(msg) =~ "no before_tool hook decided"
  end
end

defmodule Helyx.Hook.NotifyDefaultPushTest do
  # Tests reading `:notify_hook` and `:notify_hook_push` from application env.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Helyx.Hook.Notify

  @moduletag :tmp_dir

  @input %{session_id: "s1", turn_id: "t1", tool: "bash", cwd: "/r", stop_reason: :done}

  setup %{tmp_dir: dir} do
    prev = for k <- [:notify_hook, :notify_hook_push], do: {k, fetch_env(k)}
    on_exit(fn -> Enum.each(prev, &restore_env/1) end)
    push_name = :"notify_default_push_#{System.unique_integer([:positive])}"
    start_push(dir, :default_push, name: push_name)
    Application.put_env(:helyx_plugins, :notify_hook_push, push_name)
    Application.delete_env(:helyx_plugins, :notify_hook)
    :ok
  end

  defp fetch_env(key), do: Application.fetch_env(:helyx_plugins, key)
  defp restore_env({key, {:ok, value}}), do: Application.put_env(:helyx_plugins, key, value)
  defp restore_env({key, :error}), do: Application.delete_env(:helyx_plugins, key)
  defp put_hook(value), do: Application.put_env(:helyx_plugins, :notify_hook, value)

  defp stub_json(name, tag, reply \\ %{}) do
    test = self()

    Req.Test.stub(name, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {tag, JSON.decode!(body)})
      Req.Test.json(conn, reply)
    end)
  end

  defp start_push(dir, id, extra \\ []) do
    stub = {__MODULE__, id}
    stub_json(stub, id, %{"data" => [%{"status" => "ok"}]})
    opts = Keyword.merge([dir: dir, req_options: [plug: {Req.Test, stub}]], extra)
    push = start_supervised!({Helyx.Push, opts}, id: id)
    Req.Test.allow(stub, self(), push)
    :ok = Helyx.Push.register(push, "device", "ExponentPushToken[#{id}]")
    push
  end

  test "merges default push, honors overrides and disables, and stays quiet when stopped",
       %{tmp_dir: dir} do
    # Delivers to :notify_hook_push when :notify_hook is unset without mutating env.
    assert Notify.before_settle(@input) == :settle
    assert_receive {:default_push, [%{"title" => "r · done"}]}
    assert fetch_env(:notify_hook) == :error

    # Merges alongside a user :url without mutating :notify_hook (fresh session avoids cooldown).
    webhook_stub = {__MODULE__, :webhook}
    stub_json(webhook_stub, :webhook)
    user_cfg = [url: "https://ntfy.example/helyx", req_options: [plug: {Req.Test, webhook_stub}]]
    put_hook(user_cfg)
    assert Notify.before_settle(%{@input | session_id: "s-merge"}) == :settle
    assert_receive {:webhook, %{"event" => "turn_end"}}
    assert_receive {:default_push, [%{"title" => "r · done"}]}
    assert Application.get_env(:helyx_plugins, :notify_hook) == user_cfg

    # Respects explicit :push override over :notify_hook_push.
    custom = start_push(Path.join(dir, "custom"), :custom_push)
    put_hook(push: custom)
    assert Notify.before_settle(%{@input | session_id: "s-custom"}) == :settle
    assert_receive {:custom_push, [%{"title" => "r · done"}]}
    refute_receive {:default_push, _}, 50
    stop_supervised!(:custom_push)

    # Explicit nil, [], false, or push: nil keep default push off.
    for disabled <- [nil, [], false, [push: nil]] do
      put_hook(disabled)
      msg = %{@input | session_id: "s-#{inspect(disabled)}"}
      capture_log(fn -> assert Notify.before_settle(msg) == :settle end)
      refute_receive {:default_push, _}, 50
    end

    # When :notify_hook is unset and default push stops, notify stays quiet with no warning.
    Application.delete_env(:helyx_plugins, :notify_hook)
    stop_supervised!(:default_push)
    stopped = %{@input | session_id: "s2"}
    assert capture_log(fn -> assert Notify.before_settle(stopped) == :settle end) == ""
    refute_receive {:default_push, _}, 50
  end

  test "ignores an unavailable :via default push registry without blocking webhooks" do
    via = {:via, Registry, {:helyx_missing_push_registry, :push}}
    Application.put_env(:helyx_plugins, :notify_hook_push, via)

    # Absent config or explicit disable must not raise when the registry is down.
    Application.delete_env(:helyx_plugins, :notify_hook)
    assert Notify.before_settle(@input) == :settle

    for setting <- [false, [push: nil]] do
      put_hook(setting)
      capture_log(fn -> assert Notify.before_settle(@input) == :settle end)
    end

    # A webhook-only config still delivers when the default push registry is down.
    webhook_stub = {__MODULE__, :unavailable_via_webhook}
    stub_json(webhook_stub, :webhook)
    put_hook(url: "https://example.test/hook", req_options: [plug: {Req.Test, webhook_stub}])
    assert Notify.before_settle(@input) == :settle
    assert_receive {:webhook, %{"event" => "turn_end"}}
  end
end
