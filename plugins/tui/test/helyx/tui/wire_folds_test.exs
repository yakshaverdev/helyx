defmodule Helyx.TUI.WireFoldsTest do
  # The fold conformance fixtures against the TUI view model
  # (`test/fixtures/wire/README.md`).
  use ExUnit.Case, async: true

  import Helyx.Test.WireClient,
    only: [fake_server: 1, fake_upgrade: 1, fake_challenge: 1, server_frame: 3, client_frame: 1]

  alias Helyx.Client.Wire
  alias Helyx.Client.Wire.Connection
  alias Helyx.{Event, Message}
  alias Helyx.Test.{Events, WireFixtures}
  alias Helyx.Transport.WebSocket
  alias Helyx.TUI.ViewModel

  @loopback {127, 0, 0, 1}

  defp text(frame), do: server_frame(1, 1, JSON.encode!(frame))

  test "each fold leaves the state of its expect steps" do
    for fold <- WireFixtures.load("folds.json")["cases"] do
      %{"name" => name, "steps" => steps} = WireFixtures.keys!(fold, ~w(name steps), [])
      state = run_fold(name, steps, %{results: %{}, vm: nil, conn: nil, ref: nil})
      if state.conn, do: Process.exit(state.conn, :kill)
    end
  end

  # Each connection of a fold serves the steps up to its close, or to the
  # end: a close step ends the connection, and the next step opens another.
  defp run_fold(_name, [], state), do: state

  defp run_fold(name, steps, %{conn: nil} = state) do
    {segment, rest} = Enum.split_while(steps, &(not Map.has_key?(&1, "close")))
    {:ok, conn, ref} = fake_fold(segment ++ Enum.take(rest, 1))
    run_fold(name, steps, %{state | conn: conn, ref: ref})
  end

  defp run_fold(name, [step | rest], state) do
    assert map_size(step) == 1, name
    run_fold(name, rest, fold_step(name, step, state))
  end

  # A fake server that reads each request of the steps and gives it to the
  # test, sends each server frame, a reply with the id of its request, and
  # closes at a close step.
  defp fake_fold(steps) do
    test = self()

    port =
      fake_server(fn socket ->
        fake_upgrade(socket)
        fake_challenge(socket)
        _hello = client_frame(socket)
        :ok = :gen_tcp.send(socket, text(%{type: "welcome", protocol: WebSocket.protocol()}))
        _ids = Enum.reduce(steps, %{}, &fake_step({socket, test}, &1, &2))
        Process.sleep(:infinity)
      end)

    {:ok, socket, ws} = Wire.connect(@loopback, port, fn -> "token" end, Events.wait_ms())
    Connection.open(socket, ws)
  end

  defp fake_step({socket, test}, %{"client" => %{"id" => id}}, ids) do
    frame = client_frame(socket)
    send(test, {:client_frame, frame})
    Map.put(ids, id, frame["id"])
  end

  defp fake_step({socket, _test}, %{"server" => frame}, ids) do
    frame =
      if frame["type"] == "res", do: %{frame | "id" => Map.fetch!(ids, frame["id"])}, else: frame

    :ok = :gen_tcp.send(socket, text(frame))
    ids
  end

  defp fake_step({socket, _test}, %{"close" => nil}, ids) do
    :ok = :gen_tcp.close(socket)
    ids
  end

  defp fake_step({socket, _test}, %{"close" => code}, ids) do
    :ok = :gen_tcp.send(socket, server_frame(1, 8, <<code::16>>))
    ids
  end

  defp fake_step(_peer, %{"expect" => _}, ids), do: ids

  # A subscribe with after names the instance and the seq of the last event
  # that the client applied. The call returns at its reply, which the
  # reply step applies.
  defp fold_step(
         name,
         %{"client" => %{"id" => id, "op" => "subscribe", "params" => params} = client},
         state
       ) do
    opts =
      case params["after"] do
        nil ->
          []

        after_ ->
          assert after_ == %{"instance_id" => state.vm.instance_id, "seq" => state.vm.seq}, name
          [after: %{instance_id: after_["instance_id"], seq: after_["seq"]}]
      end

    result = Connection.subscribe(state.conn, params["session"], opts)
    # A reply came: no close and no deadline of the client.
    refute result in [{:error, :closed}, {:error, :timeout}], name
    # The request on the wire is the step, its id mapped.
    assert_receive {:client_frame, frame}, Events.wait_ms(), name
    assert WireFixtures.matches?(Map.delete(client, "id"), Map.delete(frame, "id")), name
    %{state | results: Map.put(state.results, id, result)}
  end

  defp fold_step(_name, %{"server" => %{"type" => "res", "id" => id}}, state) do
    case Map.fetch!(state.results, id) do
      {:ok, reply, _sub} -> %{state | vm: ViewModel.subscribed(state.vm, reply)}
      {:error, _code} -> state
    end
  end

  defp fold_step(name, %{"server" => %{"type" => "event", "event" => %{"seq" => seq}}}, state) do
    assert_receive {:helyx_event, _sub, %Event{} = event}, Events.wait_ms(), name
    assert event.seq == seq, name
    %{state | vm: ViewModel.apply(state.vm, event)}
  end

  defp fold_step(name, %{"server" => %{"type" => "session_end", "reason" => reason}}, state) do
    reason = String.to_existing_atom(reason)
    assert_receive {:helyx_end, _sub, ^reason}, Events.wait_ms(), name
    state
  end

  defp fold_step(name, %{"close" => code}, %{conn: conn, ref: ref} = state) do
    assert_receive {:DOWN, ^ref, :process, ^conn, {:shutdown, {:closed, ^code}}},
                   Events.wait_ms(),
                   name

    %{state | conn: nil, ref: nil}
  end

  defp fold_step(name, %{"expect" => expect}, state) do
    actual = %{
      "instance_id" => state.vm.instance_id,
      "seq" => state.vm.seq,
      "model" => state.vm.model,
      "running" => state.vm.running?,
      "queue" => Map.new(state.vm.queue, fn {key, count} -> {Atom.to_string(key), count} end),
      "messages" => state.vm |> ViewModel.cells() |> Enum.flat_map(&ids/1),
      "asks" => Enum.map(state.vm.asks, & &1.ask_id),
      "ui_blocks" =>
        Enum.map(
          state.vm.ui_blocks,
          &%{"call_id" => &1.call_id, "key" => &1.key, "block" => &1.block}
        )
    }

    assert WireFixtures.matches?(expect, actual), "#{name}: #{inspect(actual)}"
    state
  end

  # The messages of the transcript: a message cell, and the result of a
  # tool cell.
  defp ids(%Message{id: id}), do: [id]
  defp ids({:tool, _call, _line, %Message{id: id}}), do: [id]
  defp ids(_cell), do: []
end
