defmodule Helyx.Transport.WebSocketAuthorityTest do
  use ExUnit.Case, async: true

  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  # Reports each callback to the test and reads dynamic callback overrides from ETS.
  defmodule Recorder do
    @behaviour Helyx.Transport.WebSocket.Authority
    @impl true
    def hello(ctx, hello), do: answer(ctx, :hello, [hello], {:ok, :user})
    @impl true
    def check(ctx, auth, op, p), do: answer(ctx, :check, [auth, op, p], {:ok, p})
    @impl true
    def run(ctx, auth, op, p), do: answer(ctx, :run, [auth, op, p], {:ok, %{"ran" => op}})
    @impl true
    def result(ctx, auth, op, p, r), do: answer(ctx, :result, [auth, op, p, r], {:ok, r})
    @impl true
    def release(ctx, auth, op, p), do: answer(ctx, :release, [auth, op, p], :ok)

    defp answer({test, table}, cb, args, default) do
      send(test, {cb, args})

      case :ets.lookup(table, :answers) do
        [{:answers, %{^cb => fun}}] -> apply(fun, args)
        _ -> default
      end
    end
  end

  defmodule NotAnAuthority do
  end

  # A session id with no session and no file.
  @missing "AAAAAAAAAAAA"

  defp serve do
    core = :"core_#{System.unique_integer([:positive])}"
    table = :ets.new(__MODULE__, [:public, :set])
    set_answers(table, %{})
    start_supervised!({Helyx.Core, name: core, plugins: [Fake]}, id: :core)
    auth = {Recorder, {self(), table}}
    ws = start_supervised!({WebSocket, core: core, port: 0, authority: auth})
    %{core: core, port: WebSocket.port(ws), table: table}
  end

  defp set_answers(table, answers), do: :ets.insert(table, {:answers, answers})
  defp req(socket, id, op, params \\ %{}), do: Client.request(socket, id, op, params)

  defp assert_err(s, id, op, code, params \\ %{}) do
    assert %{"ok" => false, "error" => %{"code" => ^code}} = req(s, id, op, params)
  end

  defp hello_reply(port, build_hello) do
    {:ok, socket} = Client.upgrade(port)
    Client.send_frame(socket, build_hello.(Client.challenge(socket)))
    {socket, Client.recv(socket)}
  end

  defp assert_hello_close(port, build_hello, code) do
    {socket, reply} = hello_reply(port, build_hello)
    assert reply == {:close, code}
    :gen_tcp.close(socket)
  end

  defp assert_req_closes(port, op, params \\ %{}) do
    socket = Client.open(port)
    Client.send_request(socket, "1", op, params)
    assert {:close, 4403} = Client.until_close(socket)
    :gen_tcp.close(socket)
  end

  test "options refuse authority+token, non-authority modules, and non-loopback without auth" do
    authority = {Recorder, {self(), nil}}

    assert WebSocket.start_link(core: :c, port: 0, authority: authority, token: "t") ==
             {:error, :invalid_options}

    for bad <- [{NotAnAuthority, nil}, {"Recorder", nil}, Recorder] do
      assert WebSocket.start_link(core: :c, port: 0, authority: bad) == {:error, :invalid_options}
    end

    assert WebSocket.start_link(core: :c, port: 0, ip: {0, 0, 0, 0}) == {:error, :token_required}
  end

  describe "authority" do
    setup do: serve()

    test "hello enforces protocol/token bounds and maps errors", %{port: port, table: table} do
      # Protocol mismatch (4426) and malformed tokens (4401) reject before calling authority.
      {proto_s, proto_reply} =
        hello_reply(port, &%{Client.hello(&1, nil) | "protocol" => WebSocket.protocol() + 1})

      assert {:frame, %{"type" => "refused"}} = proto_reply
      assert {:close, 4426} = Client.until_close(proto_s)
      :gen_tcp.close(proto_s)

      for token <- [String.duplicate("t", 65), "", 7],
          do: assert_hello_close(port, &Map.put(Client.hello(&1, nil), "token", token), 4401)

      refute_received {:hello, _}

      # Valid hello passes nonce, token, proof, connection, and forwards credential to callbacks.
      {:ok, s} = Client.upgrade(port)
      nonce = Client.challenge(s)
      hello = Map.put(Client.hello(nonce, "secret"), "token", "tokenid12345")
      Client.send_frame(s, hello)
      assert {:frame, %{"type" => "welcome"}} = Client.recv(s)
      assert_receive {:hello, [fields]}
      assert fields.nonce == Base.decode64!(nonce)
      assert fields.token == "tokenid12345"
      assert fields.proof == hello["proof"]
      assert is_pid(fields.connection)
      assert %{"ok" => true} = req(s, "1", "sessions.live")
      assert_receive {:check, [:user, "sessions.live", params]}
      assert params == %{}
      :gen_tcp.close(s)

      # Absent token and proof arrive as nil; 64-byte tokens are the maximum accepted length.
      plain = Client.open(port)
      assert_receive {:hello, [%{proof: nil, token: nil}]}
      refute_received {:hello, _}
      assert %{"ok" => true} = req(plain, "1", "sessions.live")
      :gen_tcp.close(plain)

      {max_s, reply} =
        hello_reply(port, &Map.put(Client.hello(&1, nil), "token", String.duplicate("t", 64)))

      assert {:frame, %{"type" => "welcome"}} = reply
      assert_receive {:hello, [%{token: token}]}
      assert byte_size(token) == 64
      refute_received {:hello, _}
      :gen_tcp.close(max_s)

      for {ans, code} <- [
            {fn _ -> :error end, 4401},
            {fn _ -> {:error, :busy} end, 4503},
            {fn _ -> exit(:timeout) end, 4503}
          ] do
        set_answers(table, %{hello: ans})
        assert_hello_close(port, &Client.hello(&1, nil), code)
      end
    end

    test "check matches missing errors, rewrites/releases, and closes 4403", %{
      port: port,
      table: table
    } do
      # Test exit/bad_params first so no earlier abort :check messages exist in the mailbox.
      set_answers(table, %{check: fn _, _, _ -> exit(:timeout) end})
      s = Client.open(port)
      on_exit(fn -> :gen_tcp.close(s) end)

      assert_err(s, "1", "sessions.live", "timeout")
      assert_err(s, "2", "abort", "bad_params")
      assert_receive {:check, [_, "sessions.live", _]}
      refute_received {:check, [_, "abort", _]}

      # Refusal must read identically (code and text) to a missing session.
      set_answers(table, %{})

      missing_answers =
        for op <- ~w(prompt history abort subscribe) do
          ans = req(s, "m_" <> op, op, params(op, @missing))
          assert %{"ok" => false, "error" => %{"code" => "session_not_found"}} = ans
          {op, ans["error"]}
        end

      set_answers(table, %{check: fn _, _, _ -> {:error, "session_not_found"} end})

      for {op, missing} <- missing_answers do
        assert %{"ok" => false, "error" => ^missing} =
                 req(s, "r_" <> op, op, params(op, "BBBBBBBBBBBB"))
      end

      # Rewritten params apply to Core ops (releasing on failure) and subscribe.
      set_answers(table, %{
        check: fn
          _, "resume", _ -> {:ok, %{"id" => @missing}}
          _, "subscribe", _ -> {:ok, %{"session" => @missing}}
          _, _op, p -> {:ok, p}
        end
      })

      assert_err(s, "3", "resume", "not_found", %{"cwd" => File.cwd!()})
      assert_receive {:release, [:user, "resume", %{"id" => @missing}]}
      refute_received {:result, _}

      start = %{"cwd" => File.cwd!(), "model" => "fake/echo"}
      assert %{"ok" => true, "result" => %{"session" => id}} = req(s, "4", "start", start)
      assert_err(s, "5", "subscribe", "session_not_found", %{"session" => id})

      set_answers(table, %{check: fn _, _, _ -> {:close, 4403} end})
      for op <- ~w(sessions.live subscribe), do: assert_req_closes(port, op, params(op, @missing))
    end

    test "run, result, plain WS hub.* rejection, exits, and 4403 closes", %{
      core: core,
      port: port,
      table: table
    } do
      set_answers(table, %{
        run: fn
          _, "hub.records.get", _ -> {:error, "session_not_found", "session not found"}
          _, op, _ -> {:ok, %{"ran" => op}}
        end,
        result: fn
          _, "sessions.live", _, _ -> {:ok, %{"sessions" => []}}
          _, _op, _p, res -> {:ok, res}
        end
      })

      s = Client.open(port)
      assert_receive {:hello, [%{connection: conn}]}

      assert %{"ok" => true, "result" => %{"ran" => "hub.projects.list"}} =
               req(s, "1", "hub.projects.list")

      assert %{"ok" => true, "result" => %{"ran" => "sessions.saved"}} =
               req(s, "2", "sessions.saved", %{"limit" => 5})

      assert_err(s, "3", "hub.records.get", "session_not_found", %{"session" => @missing})

      # Run ops bypass check; check only fires once start/sessions.live run below.
      for op <- ~w(hub.projects.list sessions.saved hub.records.get),
          do: assert_receive({:run, [:user, ^op, _]})

      refute_received {:check, _}

      start = %{"cwd" => File.cwd!(), "model" => "fake/echo"}
      assert %{"ok" => true, "result" => %{"session" => id}} = req(s, "4", "start", start)
      assert_receive {:result, [:user, "start", ^start, %{"session" => ^id}]}
      assert %{"ok" => true, "result" => %{"sessions" => []}} = req(s, "5", "sessions.live")

      assert WebSocket.close(conn, 4403) == :ok
      assert {:close, 4403} = Client.until_close(s)
      :gen_tcp.close(s)

      set_answers(table, %{
        run: fn _, _, _ -> exit(:timeout) end,
        result: fn _, _, _, _ -> {:close, 4403} end
      })

      s2 = Client.open(port)
      assert_err(s2, "1", "hub.projects.list", "timeout")
      Client.send_request(s2, "2", "sessions.live", %{})
      assert {:close, 4403} = Client.until_close(s2)
      :gen_tcp.close(s2)

      set_answers(table, %{run: fn _, _, _ -> {:close, 4403} end})
      assert_req_closes(port, "hub.projects.list")

      plain = start_supervised!({WebSocket, core: core, port: 0}, id: :plain)
      ps = Client.open(WebSocket.port(plain))
      assert_err(ps, "1", "hub.projects.list", "unknown_op")
      :gen_tcp.close(ps)
    end

    @tag :slow
    test "op deadline ends with Core call; result has own bound", %{port: port, table: table} do
      # The deadline of sessions.live is 6,000 ms; result takes longer.
      set_answers(table, %{result: fn _, _, _, r -> Process.sleep(6_500) && {:ok, r} end})
      s = Client.open(port)
      on_exit(fn -> :gen_tcp.close(s) end)
      assert %{"ok" => true, "result" => %{"sessions" => _}} = req(s, "1", "sessions.live")
    end
  end

  defp params("prompt", id), do: %{"session" => id, "text" => "hi"}
  defp params("history", id), do: %{"session" => id, "instance_id" => "x", "before" => "y"}
  defp params("sessions.live", _id), do: %{}
  defp params(_op, id), do: %{"session" => id}
end
