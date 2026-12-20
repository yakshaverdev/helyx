defmodule Helyx.Hook.NotifyTest do
  # The notify webhook: its body, its headers, its event filter, its config
  # checks, and the answers of its hook points, with a Req.Test stub. The
  # config goes to `Notify.notify/4` directly, so the tests stay async.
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

    Keyword.merge(
      [url: "https://ntfy.example/helyx", req_options: [plug: {Req.Test, __MODULE__}]],
      extra
    )
  end

  test "an event posts its bounded body with the headers of the config" do
    env = env(headers: [{"authorization", "Bearer k"}])
    long = String.duplicate("é", 1_000)

    assert {:ok, _pid} = Notify.notify(:tool_error, @input, "bash failed: " <> long, env)

    assert_receive {:posted, "POST", headers, body}
    assert {"authorization", "Bearer k"} in headers

    assert %{"event" => "tool_error", "session_id" => "s1", "turn_id" => "t1", "tool" => "bash"} =
             body

    assert byte_size(body["text"]) <= 1_024
    assert String.starts_with?(body["text"], "bash failed: é")
    refute Map.has_key?(body, "cwd")
  end

  test "an event outside the filter posts nothing" do
    env = env(events: [:turn_end])

    assert Notify.notify(:ask, @input, "asked", env) == :skip
    assert {:ok, _pid} = Notify.notify(:turn_end, @input, "the turn ended: done", env)
    assert_receive {:posted, "POST", _headers, %{"event" => "turn_end"}}
    refute_received {:posted, _, _, _}
  end

  test "no config posts nothing, and a bad config warns and posts nothing" do
    assert Notify.notify(:turn_end, @input, "x", nil) == :skip

    for {env, key} <- [
          {[url: "ftp://host/x"], ":url"},
          {[url: "https://"], ":url"},
          {[url: "https://h/x", headers: [{"a", 1}]], ":headers"},
          {[url: "https://h/x", events: [:other]], ":events"},
          {[url: "https://h/x", nope: 1], ":notify_hook"},
          {[headers: []], ":url"},
          {[url: "https://h/x", push: "name"], ":push"},
          {%{url: "https://h/x"}, ":notify_hook"}
        ] do
      log = capture_log(fn -> assert Notify.notify(:turn_end, @input, "x", env) == :skip end)
      assert log =~ "the config :notify_hook is invalid at #{key}"
    end
  end

  test "a failed webhook is a warning in its own task" do
    Req.Test.stub(__MODULE__, &Plug.Conn.send_resp(&1, 500, "down"))
    env = [url: "https://h/x", req_options: [plug: {Req.Test, __MODULE__}]]

    log =
      capture_log(fn ->
        {:ok, pid} = Notify.notify(:turn_end, @input, "x", env)
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      end)

    assert log =~ "the notify webhook answered 500"
  end

  test "the hook points never change a call or a turn" do
    question = Map.put(@input, :tool, "question")

    assert Notify.before_tool(Map.put(question, :arguments, %{"questions" => []})) == :allow
    assert Notify.before_tool(Map.put(@input, :arguments, %{})) == :allow
    assert Notify.after_tool(Map.put(@input, :result, {:error, "boom"})) == :keep
    assert Notify.after_tool(Map.put(@input, :result, {:ok, "fine"})) == :keep
    assert Notify.before_settle(Map.put(@input, :stop_reason, :done)) == :settle
    assert Notify.limit(:before_tool) == 1_000
  end

  describe "with a push server" do
    setup context do
      dir =
        Path.join(System.tmp_dir!(), "helyx_notify_push_#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf!(dir) end)
      test = self()
      name = {__MODULE__, context.test}

      Req.Test.stub(name, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:pushed, JSON.decode!(body)})
        Req.Test.json(conn, %{"data" => [%{"status" => "ok"}]})
      end)

      push = start_supervised!({Helyx.Push, dir: dir, req_options: [plug: {Req.Test, name}]})
      Req.Test.allow(name, self(), push)
      :ok = Helyx.Push.register(push, "phone", "ExponentPushToken[abc]")
      {:ok, push: push}
    end

    test "an open ask pushes Needs you with the question and the deep link", %{push: push} do
      call =
        Map.merge(@input, %{
          tool: "question",
          arguments: %{"questions" => [%{"question" => "Ship it?"}]}
        })

      assert Notify.notify(:ask, call, "the user is asked: Ship it?", push: push) == :pushed

      assert_receive {:pushed, [message]}

      assert %{
               "title" => "Needs you",
               "body" => "Ship it?",
               "categoryId" => "ask",
               "data" => %{"kind" => "ask", "session_id" => "s1", "url" => "helyx://thread/s1"}
             } = message
    end

    test "a turn end pushes the folder and the stop reason, next to the webhook", %{push: push} do
      settle = Map.put(@input, :stop_reason, :done)

      assert {:ok, _pid} =
               Notify.notify(:turn_end, settle, "the turn ended: done", env(push: push))

      assert_receive {:posted, "POST", _headers, %{"event" => "turn_end"}}
      assert_receive {:pushed, [message]}

      assert %{"title" => "r · done", "body" => "The turn ended: done.", "categoryId" => "turn"} =
               message

      assert message["data"]["kind"] == "turn_end"
    end

    test "a tool error and a filtered event push nothing", %{push: push} do
      assert Notify.notify(:tool_error, @input, "bash failed", push: push) == :skip
      assert Notify.notify(:ask, @input, "asked", push: push, events: [:turn_end]) == :skip
      refute_receive {:pushed, _}, 50
    end
  end

  test "a push server that is not running is a warning" do
    log =
      capture_log(fn ->
        assert Notify.notify(:ask, @input, "asked", push: :no_such_push_server) == :pushed
      end)

    assert log =~ "the push server :no_such_push_server is not available"
  end
end

defmodule Helyx.Hook.NotifyDefaultPushTest do
  # Tests reading `:notify_hook` and `:notify_hook_push` from application env.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Helyx.Hook.Notify

  @input %{session_id: "s1", turn_id: "t1", tool: "bash", cwd: "/r", stop_reason: :done}

  setup context do
    previous_hook = Application.fetch_env(:helyx_plugins, :notify_hook)
    previous_push = Application.fetch_env(:helyx_plugins, :notify_hook_push)

    on_exit(fn ->
      restore_env(:notify_hook, previous_hook)
      restore_env(:notify_hook_push, previous_push)
    end)

    dir =
      Path.join(
        System.tmp_dir!(),
        "helyx_notify_default_push_#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(dir) end)

    test = self()
    stub_name = {__MODULE__, context.test}
    push_name = :"notify_default_push_#{System.unique_integer([:positive])}"

    Req.Test.stub(stub_name, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:pushed, push_name, JSON.decode!(body)})
      Req.Test.json(conn, %{"data" => [%{"status" => "ok"}]})
    end)

    push =
      start_supervised!(
        {Helyx.Push, name: push_name, dir: dir, req_options: [plug: {Req.Test, stub_name}]},
        id: :default_push
      )

    Req.Test.allow(stub_name, self(), push)
    :ok = Helyx.Push.register(push, "phone", "ExponentPushToken[abc]")
    Application.put_env(:helyx_plugins, :notify_hook_push, push_name)
    Application.delete_env(:helyx_plugins, :notify_hook)

    %{push_name: push_name, dir: dir}
  end

  defp restore_env(key, {:ok, value}), do: Application.put_env(:helyx_plugins, key, value)
  defp restore_env(key, :error), do: Application.delete_env(:helyx_plugins, key)

  test "delivers to :notify_hook_push when :notify_hook is unset, and stays quiet when stopped",
       %{push_name: push_name} do
    assert Notify.before_settle(@input) == :settle
    assert_receive {:pushed, ^push_name, [%{"title" => "r · done"}]}
    assert Application.fetch_env(:helyx_plugins, :notify_hook) == :error

    stop_supervised!(:default_push)

    log =
      capture_log(fn ->
        assert Notify.before_settle(%{@input | session_id: "s2"}) == :settle
      end)

    assert log == ""
    refute_receive {:pushed, _, _}, 50
  end

  test "merges :notify_hook_push alongside a user :url without mutating :notify_hook",
       %{push_name: push_name} do
    test = self()
    webhook_stub = {__MODULE__, :webhook}

    Req.Test.stub(webhook_stub, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:webhook, JSON.decode!(body)})
      Req.Test.json(conn, %{})
    end)

    user_config = [
      url: "https://ntfy.example/helyx",
      req_options: [plug: {Req.Test, webhook_stub}]
    ]

    Application.put_env(:helyx_plugins, :notify_hook, user_config)

    assert Notify.before_settle(@input) == :settle
    assert_receive {:webhook, %{"event" => "turn_end"}}
    assert_receive {:pushed, ^push_name, [%{"title" => "r · done"}]}
    assert Application.get_env(:helyx_plugins, :notify_hook) == user_config
  end

  test "respects explicit :push override and disabled :notify_hook values", %{
    push_name: push_name,
    dir: dir
  } do
    test = self()
    custom_stub = {__MODULE__, :custom_push}

    Req.Test.stub(custom_stub, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:custom_pushed, JSON.decode!(body)})
      Req.Test.json(conn, %{"data" => [%{"status" => "ok"}]})
    end)

    custom =
      start_supervised!(
        {Helyx.Push, dir: Path.join(dir, "custom"), req_options: [plug: {Req.Test, custom_stub}]},
        id: :custom_push
      )

    Req.Test.allow(custom_stub, self(), custom)
    :ok = Helyx.Push.register(custom, "tablet", "ExponentPushToken[def]")

    Application.put_env(:helyx_plugins, :notify_hook, push: custom)
    assert Notify.before_settle(@input) == :settle
    assert_receive {:custom_pushed, [%{"title" => "r · done"}]}
    refute_receive {:pushed, ^push_name, _}, 50

    # Explicit nil, [], false, or push: nil keep default push off.
    for disabled <- [nil, [], false, [push: nil]] do
      Application.put_env(:helyx_plugins, :notify_hook, disabled)

      capture_log(fn ->
        assert Notify.before_settle(%{@input | session_id: "s-#{inspect(disabled)}"}) == :settle
      end)

      refute_receive {:pushed, ^push_name, _}, 50
    end
  end

  test "an unavailable :via default push registry is ignored and does not block overrides or webhooks" do
    Application.put_env(
      :helyx_plugins,
      :notify_hook_push,
      {:via, Registry, {:helyx_missing_push_registry, :push}}
    )

    # Absent config or explicit disable must not raise when the registry is down.
    for setting <- [:delete, false, [push: nil]] do
      case setting do
        :delete -> Application.delete_env(:helyx_plugins, :notify_hook)
        value -> Application.put_env(:helyx_plugins, :notify_hook, value)
      end

      capture_log(fn ->
        assert Notify.before_settle(@input) == :settle
      end)
    end

    # A webhook-only config still delivers when the default push registry is down.
    test = self()
    webhook_stub = {__MODULE__, :unavailable_via_webhook}

    Req.Test.stub(webhook_stub, fn conn ->
      send(test, :webhook_delivered)
      Req.Test.text(conn, "ok")
    end)

    Application.put_env(:helyx_plugins, :notify_hook,
      url: "https://example.test/hook",
      req_options: [plug: {Req.Test, webhook_stub}]
    )

    assert Notify.before_settle(@input) == :settle
    assert_receive :webhook_delivered
  end
end
