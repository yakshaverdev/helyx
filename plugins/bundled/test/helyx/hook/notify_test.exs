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
end
