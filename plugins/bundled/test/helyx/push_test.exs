defmodule Helyx.PushTest do
  # The push server: its devices, their file, the Expo payload, the
  # cooldown, and the removal of unregistered devices, with a Req.Test stub.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Helyx.Push

  @tmp_root Path.join(System.tmp_dir!(), "helyx_push_test")
  @token "ExponentPushToken[abcdefghij123]"
  @alert %{title: "Needs you", body: "Which one?", session_id: "s 1", kind: :ask}

  setup context do
    dir = Path.join(@tmp_root, "#{context.test}-#{System.unique_integer([:positive])}")
    File.rm_rf!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    test = self()
    stub = {Req.Test, {__MODULE__, context.test}}

    Req.Test.stub({__MODULE__, context.test}, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      messages = JSON.decode!(body)
      send(test, {:posted, conn.host, conn.request_path, messages})

      tickets =
        for message <- List.wrap(messages) do
          if message["to"] == "ExpoPushToken[gone]",
            do: %{"status" => "error", "details" => %{"error" => "DeviceNotRegistered"}},
            else: %{"status" => "ok", "id" => "x"}
        end

      Req.Test.json(conn, %{"data" => tickets})
    end)

    {:ok, dir: dir, req: [plug: stub]}
  end

  defp start(context, opts \\ []) do
    {id, opts} = Keyword.pop(opts, :id, make_ref())
    opts = Keyword.merge([dir: context.dir, req_options: context.req], opts)
    start_supervised!({Push, opts}, id: id)
  end

  defp allow(server, context) do
    # The sends run in Tasks of the server, which Req.Test follows through
    # their `$callers`.
    {Req.Test, name} = context.req[:plug]
    Req.Test.allow(name, self(), server)
    server
  end

  test "register keeps one token for each device and masks it", context do
    push = start(context)

    assert Push.register(push, "phone", @token, platform: "ios") == :ok
    assert Push.register(push, "phone", "ExpoPushToken[newer_one]", platform: "ios") == :ok
    assert Push.register(push, "tablet", @token) == :ok

    assert [
             %{device_id: "phone", platform: "ios", token: "ExpoPushToken[newe…]"},
             %{device_id: "tablet", platform: nil, token: "ExponentPushToken[abcd…]"}
           ] = Push.list(push)

    refute inspect(:sys.get_state(push)) =~ "abcdefghij"
  end

  test "register rejects bad input and a full list", context do
    push = start(context, max_tokens: 2)

    assert Push.register(push, "a", "not a token") == {:error, :token}
    assert Push.register(push, "a", "https://hooks.example/x") == {:error, :token}
    assert Push.register(push, "", @token) == {:error, :device_id}
    assert Push.register(push, "a", @token, platform: "tv") == {:error, :platform}
    assert Push.register(push, "a", @token) == :ok
    assert Push.register(push, "b", @token) == :ok
    assert Push.register(push, "c", @token) == {:error, :full}
    assert Push.register(push, "b", "ExpoPushToken[again]") == :ok
    assert length(Push.list(push)) == 2
  end

  test "the devices persist with mode 0600 and unregister removes one", context do
    push = start(context, id: :first)
    :ok = Push.register(push, "phone", @token, platform: "android")
    :ok = Push.register(push, "tablet", @token)
    :ok = Push.unregister(push, "tablet")
    :ok = Push.unregister(push, "nobody")

    path = Path.join(context.dir, "push_devices.json")
    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
    :ok = stop_supervised!(:first)

    again = start(context)
    assert [%{device_id: "phone", platform: "android"}] = Push.list(again)
  end

  test "a broken file starts empty with a warning", context do
    File.mkdir_p!(context.dir)
    File.write!(Path.join(context.dir, "push_devices.json"), "{nope")

    log = capture_log(fn -> assert Push.list(start(context)) == [] end)
    assert log =~ "is invalid"
  end

  test "notify sends the Expo payload with the deep link", context do
    push = start(context) |> allow(context)
    :ok = Push.register(push, "phone", @token)

    assert Push.notify(push, Map.put(@alert, :data, %{turn_id: "t1"})) == {:ok, 1}

    assert_receive {:posted, "exp.host", "/--/api/v2/push/send", [message]}

    assert message == %{
             "to" => @token,
             "title" => "Needs you",
             "body" => "Which one?",
             "sound" => "default",
             "categoryId" => "ask",
             "data" => %{
               "session_id" => "s 1",
               "kind" => "ask",
               "url" => "helyx://thread/s%201",
               "turn_id" => "t1"
             }
           }
  end

  test "a burst of one session and kind sends once", context do
    push = start(context, cooldown_ms: 60_000) |> allow(context)
    :ok = Push.register(push, "phone", @token)

    assert Push.notify(push, @alert) == {:ok, 1}
    assert Push.notify(push, @alert) == {:skip, :cooldown}
    assert Push.notify(push, %{@alert | kind: :turn_end}) == {:ok, 1}
    assert Push.notify(push, %{@alert | session_id: "s2"}) == {:ok, 1}

    assert_receive {:posted, _, _, [%{"categoryId" => "ask", "data" => %{"session_id" => "s 1"}}]}
    assert_receive {:posted, _, _, [%{"categoryId" => "turn"}]}
    assert_receive {:posted, _, _, [%{"data" => %{"session_id" => "s2"}}]}
    refute_receive {:posted, _, _, _}, 50
  end

  test "no devices sends nothing", context do
    assert Push.notify(start(context), @alert) == {:skip, :no_devices}
    refute_receive {:posted, _, _, _}, 50
  end

  test "a DeviceNotRegistered answer removes the device", context do
    push = start(context, cooldown_ms: 0) |> allow(context)
    :ok = Push.register(push, "old", "ExpoPushToken[gone]")
    :ok = Push.register(push, "phone", @token)

    capture_log(fn ->
      assert Push.notify(push, @alert) == {:ok, 2}
      assert_receive {:posted, _, _, [_, _]}
      wait_until(fn -> length(Push.list(push)) == 1 end)
    end)

    assert [%{device_id: "phone"}] = Push.list(push)
    assert File.read!(Path.join(context.dir, "push_devices.json")) =~ "phone"
    refute File.read!(Path.join(context.dir, "push_devices.json")) =~ "gone"
  end

  test "a webhook token gets one message when webhooks are on", context do
    push = start(context, webhooks: true) |> allow(context)
    :ok = Push.register(push, "relay", "https://hooks.example/push/abc")

    assert [%{token: "https://hooks.example/…"}] = Push.list(push)
    assert Push.notify(push, @alert) == {:ok, 1}
    assert_receive {:posted, "hooks.example", "/push/abc", %{"title" => "Needs you"} = message}
    refute Map.has_key?(message, "to")
  end

  test "a failed send is a warning and holds nothing", context do
    Req.Test.stub({__MODULE__, context.test}, &Plug.Conn.send_resp(&1, 503, "down"))
    push = start(context) |> allow(context)
    :ok = Push.register(push, "phone", @token)

    log =
      capture_log(fn ->
        assert Push.notify(push, @alert) == {:ok, 1}
        wait_until(fn -> :sys.get_state(push).sends == %{} end)
      end)

    assert log =~ "the Expo push API answered 503"
    assert [%{device_id: "phone"}] = Push.list(push)
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("the condition never held")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end
end
