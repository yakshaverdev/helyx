defmodule Helyx.Client.WireIntegrationTest do
  use ExUnit.Case, async: true

  alias Helyx.Client.Wire
  alias Helyx.Client.Wire.{Connection, Reader, Writer}
  alias Helyx.Provider.Fake
  alias Helyx.Test.{Events, WireClient}
  alias Helyx.Transport.WebSocket

  @loopback {127, 0, 0, 1}

  setup do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake]})
    transport = start_supervised!({WebSocket, core: core, port: 0})
    %{port: WebSocket.port(transport), transport: transport}
  end

  defp connect(port) do
    {:ok, socket, reader} = Wire.connect(@loopback, port, fn -> "token" end, Events.wait_ms())
    {socket, reader}
  end

  defp send_ws(port, {:ping, payload}) do
    {socket, reader} = connect(port)
    mask = <<0, 0, 0, 0>>
    frame = [<<1::1, 0::3, 9::4, 1::1, byte_size(payload)::7>>, mask, payload]
    :ok = :gen_tcp.send(socket, frame)
    {socket, reader}
  end

  defp send_ws(port, frame) do
    {socket, reader} = connect(port)
    :ok = :gen_tcp.send(socket, Writer.encode_frame(frame))
    {socket, reader}
  end

  test "upgrade, oversized steer, ping/pong, invalid frame 4400, and protocol refusal 4426", c do
    {:ok, raw} = WireClient.upgrade(c.port)
    hello = WireClient.hello(WireClient.challenge(raw), "token")
    :ok = WireClient.send_frame(raw, %{hello | "protocol" => WebSocket.protocol() + 1})

    assert {:frame, %{"type" => "refused", "code" => "protocol", "server_protocol" => server}} =
             WireClient.recv(raw)

    assert server == WebSocket.protocol()
    assert {:close, 4426} = WireClient.recv(raw)
    :gen_tcp.close(raw)

    {ping_sock, _ping_reader} = send_ws(c.port, {:ping, "hello"})

    assert {:ok, <<1::1, 0::3, 10::4, 0::1, 5::7, "hello">>} =
             :gen_tcp.recv(ping_sock, 7, Events.wait_ms())

    :gen_tcp.close(ping_sock)

    {bad_sock, bad_reader} = send_ws(c.port, {:text, "not json"})
    assert {:close, 4400, _reason} = read_close(bad_sock, bad_reader)
    :gen_tcp.close(bad_sock)

    {socket, reader} = connect(c.port)
    assert {:ok, [active: false, packet: 0]} = :inet.getopts(socket, [:active, :packet])
    {:ok, conn, _ref} = Connection.open(socket, reader)

    assert {:ok, id} = Connection.start(conn, cwd: File.cwd!(), model: "fake/echo")
    assert {:ok, _snapshot, sub} = Connection.subscribe(conn, id)
    text = String.duplicate("é", 1_048_576)
    assert :ok = Connection.steer(conn, id, text)

    assert_receive {:helyx_event, ^sub,
                    %Helyx.Event{type: :message_end, data: %{message: %{role: :user} = message}}}

    assert Helyx.Message.text(message) == text
  end

  test "killed server connection closes with no code and server stop closes with 1000", c do
    {socket, reader} = connect(c.port)
    {:ok, conn, ref} = Connection.open(socket, reader)

    {:transport, inner, :supervisor, _} =
      List.keyfind(Supervisor.which_children(c.transport), :transport, 0)

    {:listener, bandit, :supervisor, _} =
      List.keyfind(Supervisor.which_children(inner), :listener, 0)

    Events.wait_until(fn ->
      case ThousandIsland.connection_pids(bandit) do
        {:ok, [_ | _] = pids} ->
          Enum.each(pids, &Process.exit(&1, :kill))
          true

        _none ->
          false
      end
    end)

    wait = Events.wait_ms()
    assert_receive {:DOWN, ^ref, :process, ^conn, {:shutdown, {:closed, nil}}}, wait

    {socket2, reader2} = connect(c.port)
    {:ok, conn2, ref2} = Connection.open(socket2, reader2)

    :ok = stop_supervised!(WebSocket)
    assert_receive {:DOWN, ^ref2, :process, ^conn2, {:shutdown, {:closed, 1000}}}, wait
  end

  defp read_close(socket, reader) do
    {:ok, messages, reader} = Reader.read(reader, next_bytes(socket))
    Enum.find(messages, &match?({:close, _code, _reason}, &1)) || read_close(socket, reader)
  end

  defp next_bytes(socket) do
    {:ok, bytes} = :gen_tcp.recv(socket, 0, Events.wait_ms())
    bytes
  end
end
