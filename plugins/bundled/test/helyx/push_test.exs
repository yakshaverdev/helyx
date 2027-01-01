defmodule Helyx.PushTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Helyx.Push

  @moduletag :tmp_dir
  @token "ExponentPushToken[abcdefghij123]"
  @alert %{title: "Needs you", body: "Which one?", session_id: "s 1", kind: :ask}

  setup ctx do
    test = self()
    stub = {__MODULE__, ctx.test}

    Req.Test.stub(stub, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      msgs = JSON.decode!(body)
      send(test, {:posted, conn.host, conn.request_path, msgs})
      Req.Test.json(conn, %{"data" => Enum.map(List.wrap(msgs), &ticket/1)})
    end)

    {:ok, stub: stub, req: [plug: {Req.Test, stub}]}
  end

  defp ticket(%{"to" => "ExpoPushToken[gone]"}),
    do: %{"status" => "error", "details" => %{"error" => "DeviceNotRegistered"}}

  defp ticket(_msg), do: %{"status" => "ok", "id" => "x"}

  defp start(ctx, opts \\ []) do
    {id, opts} = Keyword.pop(opts, :id, make_ref())
    opts = Keyword.merge([dir: ctx.tmp_dir, req_options: ctx.req], opts)
    server = start_supervised!({Push, opts}, id: id)
    Req.Test.allow(ctx.stub, self(), server)
    server
  end

  test "devices validate, cap, mask/redact, persist 0600, and recover", ctx do
    push = start(ctx, id: :first, max_tokens: 2)
    assert Push.register(push, "a", "not a token") == {:error, :token}
    assert Push.register(push, "a", "https://hooks.example/x") == {:error, :token}
    assert Push.register(push, "", @token) == {:error, :device_id}
    assert Push.register(push, "a", @token, platform: "tv") == {:error, :platform}

    assert Push.register(push, "phone", @token, platform: "ios") == :ok
    assert Push.register(push, "tablet", @token) == :ok
    assert Push.register(push, "extra", @token) == {:error, :full}
    assert Push.register(push, "phone", "ExpoPushToken[newer_one]", platform: "android") == :ok

    assert [
             %{device_id: "phone", platform: "android", token: "ExpoPushToken[newe…]"},
             %{device_id: "tablet", platform: nil, token: "ExponentPushToken[abcd…]"}
           ] = Push.list(push)

    refute inspect(:sys.get_state(push)) =~ "abcdefghij"

    :ok = Push.unregister(push, "tablet")
    :ok = Push.unregister(push, "nobody")
    path = Path.join(ctx.tmp_dir, "push_devices.json")
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    :ok = stop_supervised!(:first)
    assert [%{device_id: "phone", platform: "android"}] = Push.list(start(ctx, id: :second))
    :ok = stop_supervised!(:second)

    # Legacy persisted webhook URLs are dropped on load so they never reach Expo.
    legacy = %{
      "version" => 1,
      "devices" => [
        %{
          "device_id" => "old-hook",
          "token" => "https://hooks.example/push/abc",
          "platform" => nil,
          "registered_at" => "2026-01-01T00:00:00Z"
        }
      ]
    }

    File.write!(path, JSON.encode!(legacy))
    assert Push.list(start(ctx, id: :third)) == []
    :ok = stop_supervised!(:third)

    File.write!(path, "{nope")
    assert capture_log(fn -> assert Push.list(start(ctx)) == [] end) =~ "is invalid"
  end

  test "notify sends Expo payload, enforces cooldown, and skips empty", ctx do
    push = start(ctx, cooldown_ms: 60_000)
    assert Push.notify(push, @alert) == {:skip, :no_devices}
    refute_receive {:posted, _, _, _}, 50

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

    assert Push.notify(push, @alert) == {:skip, :cooldown}
    assert Push.notify(push, %{@alert | kind: :turn_end}) == {:ok, 1}
    assert Push.notify(push, %{@alert | session_id: "s2"}) == {:ok, 1}
    assert_receive {:posted, _, _, [%{"categoryId" => "turn"}]}
    assert_receive {:posted, _, _, [%{"data" => %{"session_id" => "s2"}}]}
    refute_receive {:posted, _, _, _}, 50

    # When configured with a server_id (e.g. TLS certificate pin), alerts carry server scope.
    scoped = start(ctx, id: :scoped, cooldown_ms: 0, server_id: "PIN_ABC")
    :ok = Push.register(scoped, "phone", @token)
    assert Push.notify(scoped, @alert) == {:ok, 1}

    assert_receive {:posted, "exp.host", "/--/api/v2/push/send",
                    [
                      %{
                        "data" => %{
                          "session_id" => "s 1",
                          "server" => "PIN_ABC",
                          "url" => "helyx://thread/s%201?server=PIN_ABC"
                        }
                      }
                    ]}
  end

  test "delivery drops DeviceNotRegistered and warns on HTTP errors without dropping", ctx do
    push = start(ctx, cooldown_ms: 0)
    :ok = Push.register(push, "old", "ExpoPushToken[gone]")
    :ok = Push.register(push, "phone", @token)

    capture_log(fn ->
      assert Push.notify(push, @alert) == {:ok, 2}
      assert_receive {:posted, _, _, [_, _]}
      wait_until(fn -> length(Push.list(push)) == 1 end)
    end)

    saved = File.read!(Path.join(ctx.tmp_dir, "push_devices.json"))
    assert [%{device_id: "phone"}] = Push.list(push)
    assert saved =~ "phone"
    refute saved =~ "gone"
    Req.Test.stub(ctx.stub, &Plug.Conn.send_resp(&1, 503, "down"))

    assert capture_log(fn ->
             assert Push.notify(push, @alert) == {:ok, 1}
             wait_until(fn -> :sys.get_state(push).sends == %{} end)
           end) =~ "the Expo push API answered 503"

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
