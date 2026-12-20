defmodule Helyx.Client.WireFixturesTest do
  # The server frames of the conformance fixtures against `Helyx.Client.Wire`
  # (`test/fixtures/wire/README.md`). Fold cases run against `Helyx.TUI.ViewModel`
  # in `plugins/tui/test/helyx/tui/wire_folds_test.exs`.
  use ExUnit.Case, async: true

  import Helyx.Test.WireClient,
    only: [fake_server: 1, fake_upgrade: 1, fake_challenge: 1, server_frame: 3, client_frame: 1]

  alias Helyx.Client.Wire
  alias Helyx.Client.Wire.Connection
  alias Helyx.Event
  alias Helyx.Session.Snapshot
  alias Helyx.Test.{Events, WireFixtures}
  alias Helyx.Transport.WebSocket

  @loopback {127, 0, 0, 1}

  setup_all do
    %{frames: WireFixtures.load("server_frames.json")}
  end

  defp text(frame), do: server_frame(1, 1, JSON.encode!(frame))

  test "each handshake gets its result", %{frames: frames} do
    for handshake <- frames["handshake"] do
      %{"name" => name, "frames" => [first | rest], "expect" => expect} =
        WireFixtures.keys!(handshake, ~w(name frames expect), [])

      port =
        fake_server(fn socket ->
          fake_upgrade(socket)
          :ok = :gen_tcp.send(socket, text(first))
          # The hello, or the close of a client that refused the first frame.
          _hello_or_closed = :gen_tcp.recv(socket, 0, Events.wait_ms())
          _sent_or_closed = :gen_tcp.send(socket, Enum.map(rest, &text/1))
          Process.sleep(:infinity)
        end)

      result = Wire.connect(@loopback, port, fn -> "token" end, Events.wait_ms())

      case expect do
        "welcome" -> assert {:ok, _socket, _ws} = result, name
        "broken" -> assert {:error, :broken} = result, name
        %{"refused" => protocol} -> assert {:error, {:refused, ^protocol}} = result, name
      end
    end
  end

  # A fake server that passes the handshake, reads one request, and sends
  # `frames`, each `res` with the id of that request; a connection of the
  # test to it.
  defp served(frames) do
    port =
      fake_server(fn socket ->
        fake_upgrade(socket)
        fake_challenge(socket)
        _hello = client_frame(socket)
        :ok = :gen_tcp.send(socket, text(%{type: "welcome", protocol: WebSocket.protocol()}))
        %{"id" => id} = client_frame(socket)
        :ok = :gen_tcp.send(socket, Enum.map(frames, &text(with_id(&1, id))))
        Process.sleep(:infinity)
      end)

    {:ok, socket, ws} = Wire.connect(@loopback, port, fn -> "token" end, Events.wait_ms())
    Connection.open(socket, ws)
  end

  defp with_id(%{"type" => "res"} = res, id), do: %{res | "id" => id}
  defp with_id(frame, _id), do: frame

  # The request of `op` that the client of the TUI sends.
  defp request(conn, "subscribe", %{"result" => %{"replay" => _}}),
    do: Connection.subscribe(conn, "s1", after: %{instance_id: "i1", seq: 4})

  defp request(conn, "subscribe", _res), do: Connection.subscribe(conn, "s1")
  defp request(conn, "start", _res), do: Connection.start(conn, cwd: "/", model: "fake/echo")
  defp request(conn, "resume", _res), do: Connection.resume(conn, id: "AAAAAAAAAAAA")
  defp request(conn, "sessions.saved", _res), do: Connection.list_saved(conn)
  defp request(conn, "steer", _res), do: Connection.steer(conn, "s1", "hi")

  defp assert_broken(conn, ref, name) do
    assert_receive {:DOWN, ^ref, :process, ^conn, {:shutdown, :broken}}, Events.wait_ms(), name
  end

  test "each reply is taken or is a contract break", %{frames: frames} do
    for res <- frames["res"] do
      %{"name" => name, "op" => op, "frame" => frame, "expect" => expect} =
        WireFixtures.keys!(res, ~w(name op frame expect), [])

      {:ok, conn, ref} = served([frame])
      result = request(conn, op, frame)

      case expect do
        "valid" ->
          refute result == {:error, :closed}, name
          assert Process.alive?(conn), name

        "broken" ->
          assert result == {:error, :closed}, name
          assert_broken(conn, ref, name)
      end

      Process.exit(conn, :kill)
    end
  end

  # The subscribe reply of each event and session_end case: the first valid
  # snapshot of the fixtures, whose sub is "0".
  defp snapshot_res(frames) do
    Enum.find(
      frames["res"],
      &match?(%{"expect" => "valid", "frame" => %{"result" => %{"snapshot" => _}}}, &1)
    )["frame"]
  end

  test "each event is taken, ignored, or a contract break", %{frames: frames} do
    for event <- frames["event"] do
      %{"name" => name, "frame" => frame, "expect" => expect} =
        WireFixtures.keys!(event, ~w(name frame expect), [])

      ended = %{"type" => "session_end", "sub" => "0", "reason" => "stopped"}
      {:ok, conn, ref} = served([snapshot_res(frames), frame, ended])
      assert {:ok, %Snapshot{}, "0"} = Connection.subscribe(conn, "s1"), name

      case expect do
        "valid" ->
          assert_receive {:helyx_event, _sub, %Event{}}, Events.wait_ms(), name
          assert_receive {:helyx_end, "0", :stopped}, Events.wait_ms(), name

        # The session_end after it shows that the connection took it.
        "ignored" ->
          assert_receive {:helyx_end, "0", :stopped}, Events.wait_ms(), name
          refute_received {:helyx_event, _sub, _event}, name

        "broken" ->
          assert_broken(conn, ref, name)
          refute_received {:helyx_event, _sub, _event}, name
      end

      Process.exit(conn, :kill)
    end
  end

  test "each session_end ends its subscription or is a contract break", %{frames: frames} do
    for session_end <- frames["session_end"] do
      %{"name" => name, "frame" => frame, "expect" => expect} =
        WireFixtures.keys!(session_end, ~w(name frame expect), [])

      {:ok, conn, ref} = served([snapshot_res(frames), frame])
      assert {:ok, %Snapshot{}, sub} = Connection.subscribe(conn, "s1"), name

      case expect do
        "valid" ->
          reason = String.to_existing_atom(frame["reason"])
          assert_receive {:helyx_end, ^sub, ^reason}, Events.wait_ms(), name

        "broken" ->
          assert_broken(conn, ref, name)
      end

      Process.exit(conn, :kill)
    end
  end
end
