defmodule CodingAgent.WireTest do
  use ExUnit.Case, async: true

  import Helyx.Test.WireClient,
    only: [fake_challenge: 1, fake_server: 1, fake_upgrade: 1, server_frame: 3, client_frame: 1]

  alias CodingAgent.Wire
  alias Helyx.Transport.WebSocket

  test "handles coalesced upgrade+challenge, pings, fragmented text frames, and queued events before res" do
    test = self()

    port =
      fake_server(fn socket ->
        fake_upgrade(socket)
        fake_challenge(socket)
        _hello = client_frame(socket)

        welcome = JSON.encode!(%{"type" => "welcome", "protocol" => WebSocket.protocol()})
        :ok = :gen_tcp.send(socket, server_frame(1, 1, welcome))

        %{"type" => "req", "id" => id, "op" => "prompt"} = client_frame(socket)

        # Interleave a ping, an early event before res, and a 2-part fragmented res.
        :ok = :gen_tcp.send(socket, server_frame(1, 9, "hi"))

        early =
          JSON.encode!(%{
            "type" => "event",
            "sub" => "s1",
            "event" => %{"type" => "turn_start", "seq" => 1}
          })

        :ok = :gen_tcp.send(socket, server_frame(1, 1, early))

        res = JSON.encode!(%{"type" => "res", "id" => id, "ok" => true, "result" => %{"x" => 1}})
        {part1, part2} = String.split_at(res, 10)
        :ok = :gen_tcp.send(socket, server_frame(0, 1, part1))
        :ok = :gen_tcp.send(socket, server_frame(1, 0, part2))

        # Verify the client answered our ping with a masked pong carrying "hi".
        {:ok, <<1::1, 0::3, 10::4, 1::1, 2::7, mask::binary-size(4), body::binary-size(2)>>} =
          :gen_tcp.recv(socket, 8, 5_000)

        send(test, {:pong, :crypto.exor(body, binary_part(mask, 0, 2))})

        :ok = :gen_tcp.send(socket, server_frame(1, 8, <<4408::16>>))
        Process.sleep(100)
      end)

    assert {:ok, client} = Wire.connect({127, 0, 0, 1}, port, fn -> "tok" end, 5_000)
    assert {:ok, %{"x" => 1}, client} = Wire.request(client, "prompt", %{})
    assert_receive {:pong, "hi"}
    assert {:event, %{"type" => "turn_start", "seq" => 1}, client} = Wire.next_event(client, "s1")
    assert {:closed, 4408} = Wire.next_event(client, "s1")
    Wire.close(client)
  end

  test "rejects bad HTTP upgrades, masked server frames, oversized handshake frames, and own-protocol refusal" do
    protocol = WebSocket.protocol()

    http_403 =
      fake_server(fn socket ->
        {:ok, _} = :gen_tcp.recv(socket, 0, 5_000)
        :ok = :gen_tcp.send(socket, "HTTP/1.1 403 Forbidden\r\n\r\n")
        Process.sleep(100)
      end)

    assert {:error, "the upgrade got HTTP 403"} =
             Wire.connect({127, 0, 0, 1}, http_403, fn -> "tok" end, 5_000)

    masked_server =
      fake_server(fn socket ->
        fake_upgrade(socket)
        # Server frame with MASK=1 is a protocol violation.
        :ok = :gen_tcp.send(socket, <<1::1, 0::3, 1::4, 1::1, 0::7, 0::32>>)
        Process.sleep(100)
      end)

    assert {:error, :broken} = Wire.connect({127, 0, 0, 1}, masked_server, fn -> "tok" end, 5_000)

    over_handshake =
      fake_server(fn socket ->
        fake_upgrade(socket)

        # Header claims 65_537 bytes during handshake (cap is 65_536); must reject before reading body.
        :ok = :gen_tcp.send(socket, <<1::1, 0::3, 1::4, 0::1, 127::7, 65_537::64>>)
        Process.sleep(100)
      end)

    assert {:error, :broken} =
             Wire.connect({127, 0, 0, 1}, over_handshake, fn -> "tok" end, 5_000)

    own_protocol_refused =
      fake_server(fn socket ->
        fake_upgrade(socket)
        fake_challenge(socket)
        _hello = client_frame(socket)

        frame =
          JSON.encode!(%{
            "type" => "refused",
            "code" => "protocol",
            "server_protocol" => protocol
          })

        :ok = :gen_tcp.send(socket, server_frame(1, 1, frame))
        Process.sleep(100)
      end)

    assert {:error, :broken} =
             Wire.connect({127, 0, 0, 1}, own_protocol_refused, fn -> "tok" end, 5_000)
  end

  test "acks at event 1,024 while unread events remain in the buffer and sustains 20,000 events" do
    test = self()
    total = 20_000
    pre_burst = 2_048

    port =
      fake_server(fn socket ->
        fake_upgrade(socket)
        fake_challenge(socket)
        _hello = client_frame(socket)

        welcome = JSON.encode!(%{"type" => "welcome", "protocol" => WebSocket.protocol()})
        :ok = :gen_tcp.send(socket, server_frame(1, 1, welcome))

        sender = self()

        reader =
          spawn(fn ->
            read_acks = fn read_acks ->
              try do
                case client_frame(socket) do
                  %{"type" => "ack", "sub" => "s1", "seq" => seq} ->
                    send(sender, {:ack, seq})
                    send(test, {:ack, seq})
                    read_acks.(read_acks)

                  _other ->
                    :ok
                end
              rescue
                MatchError -> :ok
              end
            end

            read_acks.(read_acks)
          end)

        send_event = fn seq ->
          frame =
            JSON.encode!(%{
              "type" => "event",
              "sub" => "s1",
              "event" => %{"type" => "message_update", "seq" => seq}
            })

          :ok = :gen_tcp.send(socket, server_frame(1, 1, frame))
        end

        # Send 2,048 events up front so events 1,025..2,048 remain unread when client reads 1,024.
        Enum.each(1..pre_burst, send_event)

        # Require ack(1024) before sending the rest.
        receive do
          {:ack, 1_024} ->
            Enum.each((pre_burst + 1)..total, send_event)
            :ok = :gen_tcp.send(socket, server_frame(1, 8, <<1000::16>>))
        after
          5_000 ->
            :ok = :gen_tcp.send(socket, server_frame(1, 8, <<4408::16>>))
        end

        Process.sleep(100)
        Process.exit(reader, :kill)
      end)

    assert {:ok, client} = Wire.connect({127, 0, 0, 1}, port, fn -> "tok" end, 5_000)

    # Read ONLY events 1..1,024; events 1,025..2,048 are still unread in the socket/buffer.
    mid =
      Enum.reduce(1..1_024, client, fn expected_seq, c ->
        assert {:event, %{"seq" => ^expected_seq}, c} = Wire.next_event(c, "s1")
        c
      end)

    # Must ack 1,024 immediately even though 1,024 unread events are still buffered.
    assert_receive {:ack, 1_024}, 5_000

    final =
      Enum.reduce(1_025..total, mid, fn expected_seq, c ->
        assert {:event, %{"seq" => ^expected_seq}, c} = Wire.next_event(c, "s1")
        c
      end)

    assert {:closed, 1000} = Wire.next_event(final, "s1")
    Wire.close(final)
  end
end
