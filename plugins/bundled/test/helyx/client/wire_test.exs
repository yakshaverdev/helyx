defmodule Helyx.Client.WireTest do
  use ExUnit.Case, async: true

  import Helyx.Test.WireClient

  alias Helyx.Client.Wire
  alias Helyx.Transport.WebSocket

  @token "the-token"
  @loopback {127, 0, 0, 1}
  # Handshake deadline for tests that must expire; leaves headroom on loaded hosts.
  @load_ms 500

  # Every result of a test, an error too, is checked for the token.
  defp connect(port, timeout \\ 5_000) do
    result = Wire.connect(@loopback, port, fn -> @token end, timeout)
    refute inspect(result) =~ @token
    result
  end

  defp server_text(socket, frame), do: :ok = :gen_tcp.send(socket, server_frame(1, 1, frame))
  defp welcome, do: JSON.encode!(%{type: "welcome", protocol: WebSocket.protocol()})

  defp hold_server(fun) do
    fake_server(fn socket ->
      fun.(socket)
      Process.sleep(:infinity)
    end)
  end

  # Passes upgrade + challenge, reads hello, notifies the test, then runs `reply`.
  defp server(reply) do
    test = self()

    hold_server(fn socket ->
      fake_upgrade(socket)
      nonce = fake_challenge(socket)
      send(test, {:hello, nonce, client_frame(socket)})
      reply.(socket)
    end)
  end

  # A welcome of `size` bytes padded with "é", and a split offset inside the first "é".
  defp padded_welcome(size) do
    prefix = ~s({"type":"welcome","protocol":#{WebSocket.protocol()},"x":")
    room = size - byte_size(prefix) - 2
    fill = String.duplicate("é", div(room, 2)) <> String.duplicate("a", rem(room, 2))
    {prefix <> fill <> ~s("}), byte_size(prefix) + 1}
  end

  defp assert_frame_bound(port, true), do: assert({:ok, _socket, _ws} = connect(port))
  defp assert_frame_bound(port, false), do: assert(connect(port) == {:error, :broken})

  defp pings(socket) do
    with :ok <- :gen_tcp.send(socket, :binary.copy(<<0x89, 0>>, 10_000)), do: pings(socket)
  end

  test "the hello holds the protocol and the proof of the token; a welcome gives the socket" do
    port = server(&server_text(&1, welcome()))
    assert {:ok, socket, _ws} = connect(port)

    assert_receive {:hello, nonce, hello}
    proof = :crypto.mac(:hmac, :sha256, :crypto.hash(:sha256, @token), nonce)

    assert hello == %{
             "type" => "hello",
             "protocol" => WebSocket.protocol(),
             "proof" => Base.encode64(proof)
           }

    assert {:ok, [active: false, packet: 0]} = :inet.getopts(socket, [:active, :packet])

    # A partial post-welcome ping arriving in the same TCP read as welcome is preserved.
    test = self()
    ping = IO.iodata_to_binary(server_frame(1, 9, "ok"))
    <<ping_head::binary-size(1), ping_tail::binary>> = ping

    port2 =
      server(fn sock ->
        send(test, {:partial_ping_srv, self()})
        :ok = :gen_tcp.send(sock, [server_frame(1, 1, welcome()), ping_head])
        receive do: (:rest -> :ok = :gen_tcp.send(sock, ping_tail))
        send(test, {:pong, client_raw(sock)})
      end)

    assert {:ok, sock2, ws2} = connect(port2)
    assert_receive {:partial_ping_srv, srv}
    {:ok, _conn, _ref} = Helyx.Client.Wire.Connection.open(sock2, ws2)
    send(srv, :rest)
    assert_receive {:pong, {10, "ok"}}
  end

  test "refused gives the protocol of the server; any other value is a contract break" do
    longest = String.to_integer(String.duplicate("9", 310))

    cases =
      [{99, {:refused, 99}}, {0, {:refused, 0}}, {longest, {:refused, longest}}] ++
        Enum.map([longest * 10 + 9, "99", -1, 1.0], &{&1, :broken})

    for {value, expected} <- cases do
      refused = JSON.encode!(%{type: "refused", code: "protocol", server_protocol: value})
      assert connect(server(&server_text(&1, refused))) == {:error, expected}, inspect(value)
    end
  end

  test "rejects disallowed handshake frames and invalid challenge nonces" do
    bad_frames = [
      server_frame(1, 1, "not json"),
      server_frame(1, 1, JSON.encode!(%{type: "welcome", protocol: WebSocket.protocol() + 1})),
      server_frame(1, 2, welcome()),
      # Masked frame, reserved bit, unexpected continuation, ping over 125 bytes.
      [<<1::1, 0::3, 1::4, 1::1, 0::7>>, <<0::32>>],
      [<<1::1, 1::3, 1::4, 0::1, 0::7>>],
      server_frame(1, 0, welcome()),
      server_frame(1, 9, String.duplicate("p", 126))
    ]

    for frame <- bad_frames do
      assert connect(server(&(:ok = :gen_tcp.send(&1, frame)))) == {:error, :broken}
    end

    for nonce <- [Base.encode64(<<0::248>>), Base.encode64(<<0::264>>), "%%", 32] do
      port =
        hold_server(fn socket ->
          fake_upgrade(socket)
          server_text(socket, JSON.encode!(%{type: "challenge", nonce: nonce}))
        end)

      assert connect(port) == {:error, :broken}, inspect(nonce)
    end
  end

  test "enforces handshake frame and upgrade header bounds with whole or fragmented welcome" do
    max = Helyx.Client.Wire.Reader.handshake_max_frame()

    for {size, ok?} <- [{max - 1, true}, {max, true}, {max + 1, false}] do
      {text, _cut} = padded_welcome(size)
      assert_frame_bound(server(&(_ = :gen_tcp.send(&1, server_frame(1, 1, text)))), ok?)
    end

    for {size, ok?} <- [{max, true}, {max + 1, false}] do
      {text, cut} = padded_welcome(size)
      assert byte_size(text) == size

      port =
        server(fn socket ->
          <<first::binary-size(^cut), rest::binary>> = text
          :ok = :gen_tcp.send(socket, server_frame(0, 1, first))
          :ok = :gen_tcp.send(socket, server_frame(1, 9, String.duplicate("p", 125)))
          _ = :gen_tcp.send(socket, server_frame(1, 0, rest))
        end)

      assert_frame_bound(port, ok?)
    end

    # Upgrade reply header head bound (512 KiB) and split header terminator across chunks.
    challenge = JSON.encode!(%{type: "challenge", nonce: Base.encode64(<<0::256>>)})
    reply_frames = [server_frame(1, 1, challenge), server_frame(1, 1, welcome())]

    for {len, ok?} <- [{1_000, true}, {524_288, false}] do
      port =
        hold_server(fn socket ->
          fake_upgrade(socket, ["X-Long: " <> String.duplicate("a", len)])
          _ = :gen_tcp.send(socket, reply_frames)
        end)

      result = connect(port)
      assert match?({:ok, _socket, _ws}, result) == ok?, inspect(result)
    end

    split_port =
      hold_server(fn socket ->
        accept = fake_accept(socket)

        head =
          "HTTP/1.1 101 Switching Protocols\r\n" <>
            "Upgrade: WebSocket\r\n" <>
            "Connection: keep-alive, Upgrade\r\n" <>
            "Sec-WebSocket-Accept: \t#{accept}\t \r\n\r\n"

        # Split right inside the \r\n\r\n terminator and coalesce early challenge+welcome bytes.
        cut = byte_size(head) - 2
        <<part1::binary-size(^cut), part2::binary>> = head
        :ok = :gen_tcp.send(socket, part1)
        Process.sleep(10)
        :ok = :gen_tcp.send(socket, [part2, reply_frames])
      end)

    assert {:ok, _socket, _ws} = connect(split_port)
  end

  test "returns error texts for close, bad upgrade, truncated frames, timeout, and refused TCP" do
    close = server(&(:ok = :gen_tcp.send(&1, server_frame(1, 8, <<4401::16>>))))
    assert connect(close) == {:error, "the server closed the connection with 4401"}

    status =
      hold_server(fn socket ->
        fake_accept(socket)
        :ok = :gen_tcp.send(socket, "HTTP/1.1 503 Service Unavailable\r\n\r\n")
      end)

    assert connect(status) == {:error, "the upgrade got HTTP 503"}

    # Fail fast on non-HTTP banners or non-101 status lines without waiting for \r\n\r\n.
    for {reply, expected} <- [
          {"SSH-2.0-OpenSSH_9.6\r\n", "the reply to the upgrade is not a WebSocket upgrade"},
          {"HTTP/1.1 503 Service Unavailable\r\n", "the upgrade got HTTP 503"},
          {"HTTP/1.0 503 Service Unavailable\r\n\r\n", "the upgrade got HTTP 503"},
          {"HTTP/1.0 101 Switching Protocols\r\n\r\n",
           "the reply to the upgrade is not a WebSocket upgrade"}
        ] do
      held =
        hold_server(fn socket ->
          fake_accept(socket)
          :ok = :gen_tcp.send(socket, reply)
        end)

      assert connect(held, 5_000) == {:error, expected}, inspect(reply)
    end

    assert connect(hold_server(&fake_upgrade(&1, [], "wrong"))) ==
             {:error, "the reply to the upgrade is not a WebSocket upgrade"}

    for bad_headers <- [
          ["Sec-WebSocket-Extensions: permessage-deflate"],
          ["Sec-WebSocket-Protocol: chat"],
          ["X-Smuggled: ok\nInjected: yes"],
          ["X-Null: ok\0bad"],
          ["Upgrade: h2c"]
        ] do
      assert connect(hold_server(&fake_upgrade(&1, bad_headers))) ==
               {:error, "the reply to the upgrade is not a WebSocket upgrade"},
             inspect(bad_headers)
    end

    assert connect(hold_server(fn _s -> :ok end), 100) ==
             {:error, "no welcome from the server in 100 ms"}

    for cut <- [<<0x81, 126, 1>>, <<0x81, 127, 0, 0, 0>>] do
      port =
        server(fn socket ->
          :ok = :gen_tcp.send(socket, cut)
          :gen_tcp.close(socket)
        end)

      assert connect(port) == {:error, "the server closed the connection"}
    end

    {:ok, listen} = :gen_tcp.listen(0, ip: @loopback)
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)
    assert connect(port) == {:error, "connection refused"}
  end

  test "pings waiting in the socket do not keep the handshake past its deadline" do
    # The linked fake server can crash when the client closes at its deadline.
    Process.flag(:trap_exit, true)

    assert connect(server(&pings/1), @load_ms) ==
             {:error, "no welcome from the server in #{@load_ms} ms"}
  end
end
