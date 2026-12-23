defmodule Helyx.Client.WireFixturesTest do
  # Server frames of the conformance fixtures (`test/fixtures/wire/README.md`).
  # Fold cases run in `plugins/tui/test/helyx/tui/wire_folds_test.exs`.
  use ExUnit.Case, async: true

  import Helyx.Test.WireClient

  alias Helyx.Client.Wire
  alias Helyx.Client.Wire.Connection
  alias Helyx.Event
  alias Helyx.Session.Snapshot
  alias Helyx.Test.{Events, WireFixtures}
  alias Helyx.Transport.WebSocket

  @loopback {127, 0, 0, 1}
  @stopped %{"type" => "session_end", "sub" => "0", "reason" => "stopped"}

  setup_all do
    frames = WireFixtures.load("server_frames.json")
    snap? = &match?(%{"expect" => "valid", "frame" => %{"result" => %{"snapshot" => _}}}, &1)
    %{frames: frames, snapshot: Enum.find(frames["res"], snap?)["frame"]}
  end

  defp text(frame), do: server_frame(1, 1, JSON.encode!(frame))
  defp with_id(%{"type" => "res"} = res, id), do: %{res | "id" => id}
  defp with_id(frame, _id), do: frame
  defp connect(port), do: Wire.connect(@loopback, port, fn -> "token" end, Events.wait_ms())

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

    {:ok, socket, ws} = connect(port)
    Connection.open(socket, ws)
  end

  defp subscribe_served(frames, name) do
    {:ok, conn, ref} = served(frames)
    res = Connection.subscribe(conn, "s1")
    assert match?({:ok, %Snapshot{}, "0"}, res), name
    {:ok, %Snapshot{}, sub} = res
    {conn, ref, sub}
  end

  defp send_op(conn, "subscribe", %{"result" => %{"replay" => _}}),
    do: Connection.subscribe(conn, "s1", after: %{instance_id: "i1", seq: 4})

  defp send_op(conn, "subscribe", _res), do: Connection.subscribe(conn, "s1")
  defp send_op(conn, "start", _res), do: Connection.start(conn, cwd: "/", model: "fake/echo")
  defp send_op(conn, "resume", _res), do: Connection.resume(conn, id: "AAAAAAAAAAAA")
  defp send_op(conn, "sessions.saved", _res), do: Connection.list_saved(conn)
  defp send_op(conn, "sessions.live", _res), do: Connection.list_live(conn)
  defp send_op(conn, "steer", _res), do: Connection.steer(conn, "s1", "hi")

  defp assert_broken(conn, ref, name) do
    assert_receive {:DOWN, ^ref, :process, ^conn, {:shutdown, :broken}}, Events.wait_ms(), name
  end

  test "each handshake gets its result", %{frames: frames} do
    for hs <- frames["handshake"] do
      %{"name" => name, "frames" => [first | rest], "expect" => expect} =
        WireFixtures.keys!(hs, ~w(name frames expect), [])

      port =
        fake_server(fn socket ->
          fake_upgrade(socket)
          :ok = :gen_tcp.send(socket, text(first))
          _ = :gen_tcp.recv(socket, 0, Events.wait_ms())
          _ = :gen_tcp.send(socket, Enum.map(rest, &text/1))
          Process.sleep(:infinity)
        end)

      result = connect(port)

      case expect do
        "welcome" -> assert match?({:ok, _socket, _ws}, result), name
        "broken" -> assert result == {:error, :broken}, name
        %{"refused" => protocol} -> assert result == {:error, {:refused, protocol}}, name
      end
    end
  end

  test "each reply is taken or is a contract break", %{frames: frames} do
    for res <- frames["res"] do
      %{"name" => name, "op" => op, "frame" => frame, "expect" => expect} =
        WireFixtures.keys!(res, ~w(name op frame expect), [])

      {:ok, conn, ref} = served([frame])
      result = send_op(conn, op, frame)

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

  test "each subscribed event and session_end matches its fixture expectation", %{
    frames: frames,
    snapshot: snapshot
  } do
    wait = Events.wait_ms()

    cases =
      Enum.map(frames["event"], &{:event, &1}) ++
        Enum.map(frames["session_end"], &{:session_end, &1})

    for {kind, item} <- cases do
      %{"name" => name, "frame" => frame, "expect" => expect} =
        WireFixtures.keys!(item, ~w(name frame expect), [])

      extra = if kind == :event, do: [frame, @stopped], else: [frame]
      {conn, ref, sub} = subscribe_served([snapshot | extra], name)

      case {kind, expect} do
        {:event, "valid"} ->
          assert_receive {:helyx_event, _sub, %Event{}}, wait, name
          assert_receive {:helyx_end, "0", :stopped}, wait, name

        {:event, "ignored"} ->
          assert_receive {:helyx_end, "0", :stopped}, wait, name
          refute_received {:helyx_event, _sub, _event}, name

        {:event, "broken"} ->
          assert_broken(conn, ref, name)
          refute_received {:helyx_event, _sub, _event}, name

        {:session_end, "valid"} ->
          reason = String.to_existing_atom(frame["reason"])
          assert_receive {:helyx_end, ^sub, ^reason}, wait, name

        {:session_end, "broken"} ->
          assert_broken(conn, ref, name)
      end

      Process.exit(conn, :kill)
    end
  end
end
