defmodule Helyx.ChangesTest do
  use ExUnit.Case, async: true

  alias Helyx.Changes
  alias Helyx.Changes.Store

  test "touch, snapshot, wait, coalescing, validation, and topic cap" do
    core = :"changes_core_#{System.unique_integer([:positive])}"
    on_exit(fn -> Changes.clear(core) end)

    # Validates static dotted topic names only.
    for bad <- [
          "",
          "nodot",
          "Upper.Case",
          "app.bad-dash",
          "app..two",
          String.duplicate("a", 60) <> ".bcdef"
        ] do
      assert {:error, :invalid_topic} = Changes.touch(core, bad)
    end

    # Initial nil cursor returns immediately with changed: true.
    first = Changes.wait(core, nil, wait_ms: 500, coalesce_ms: 5)
    assert first.changed == true
    assert is_binary(first.boot) and first.boot != ""
    assert first.revs == %{}

    # Mismatched boot token returns immediately (reconnect after server restart).
    stale_boot = Changes.wait(core, %{boot: "old-boot", revs: %{}}, wait_ms: 500, coalesce_ms: 5)
    assert stale_boot.changed == true
    assert stale_boot.boot == first.boot

    # Matching cursor times out cleanly with changed: false.
    timed_out =
      Changes.wait(core, %{boot: first.boot, revs: first.revs}, wait_ms: 30, coalesce_ms: 5)

    assert timed_out.changed == false
    assert timed_out.revs == %{}

    # Register-before-read + burst coalescing wakes a waiter once with the final counter.
    waiter =
      Task.async(fn ->
        Changes.wait(core, %{boot: first.boot, revs: first.revs}, wait_ms: 5_000, coalesce_ms: 30)
      end)

    Process.sleep(20)
    for _ <- 1..5, do: assert(:ok = Changes.touch(core, "app.people"))
    res = Task.await(waiter, 5_000)
    assert res.changed == true
    assert res.revs == %{"app.people" => 5}

    # Coalescing clamps to the remaining deadline after receiving the wake signal.
    t0 = System.monotonic_time(:millisecond)

    clamped =
      Task.async(fn ->
        Changes.wait(core, %{boot: first.boot, revs: res.revs}, wait_ms: 150, coalesce_ms: 500)
      end)

    Process.sleep(110)
    assert :ok = Changes.touch(core, "app.people")
    clamped_res = Task.await(clamped, 500)
    elapsed = System.monotonic_time(:millisecond) - t0
    assert clamped_res.changed == true
    assert clamped_res.revs["app.people"] == 6
    assert elapsed < 220

    # Stale revision cursor returns immediately without waiting.
    stale_rev =
      Changes.wait(core, %{boot: first.boot, revs: %{"app.people" => 4}}, wait_ms: 5_000)

    assert stale_rev.changed == true
    assert stale_rev.revs == %{"app.people" => 6}

    # Enforces per-Core max topic cap (128) while existing topics still bump.
    for i <- 2..Store.max_topics_per_core() do
      assert :ok = Changes.touch(core, "app.topic_#{i}")
    end

    assert {:error, :too_many_topics} = Changes.touch(core, "app.overflow_topic")
    assert :ok = Changes.touch(core, "app.people")
    assert Changes.snapshot(core).revs["app.people"] == 7
  end

  test "changes.wait extension serves cursors over WebSocket and rejects invalid params" do
    uid = System.unique_integer([:positive])
    core = :"changes_ws_core_#{uid}"
    token = "changes-token-#{uid}"
    on_exit(fn -> Changes.clear(core) end)

    start_supervised!({Helyx.Core, name: core, plugins: [Helyx.Provider.Fake]}, id: :core)

    transport =
      start_supervised!(
        {Helyx.Transport.WebSocket,
         core: core,
         port: 0,
         token: token,
         extensions: [{Helyx.Changes.Extension, [coalesce_ms: 10]}]},
        id: :ws
      )

    port = Helyx.Transport.WebSocket.port(transport)
    client = Helyx.Test.WireClient.open(port, token)
    on_exit(fn -> :gen_tcp.close(client) end)

    assert %{"ok" => true, "result" => %{"boot" => boot, "revs" => %{}, "changed" => true}} =
             Helyx.Test.WireClient.request(client, "w1", "changes.wait", %{})

    # Invalid cursor or out-of-range wait_ms returns bad_params.
    assert %{"ok" => false, "error" => %{"code" => "bad_params"}} =
             Helyx.Test.WireClient.request(client, "w2", "changes.wait", %{"wait_ms" => 99_999})

    assert %{"ok" => false, "error" => %{"code" => "bad_params"}} =
             Helyx.Test.WireClient.request(client, "w3", "changes.wait", %{
               "after" => %{"boot" => boot, "revs" => %{"bad-topic" => 1}}
             })

    # Blocks until touch wakes it, without holding the encoder slot.
    wait_task =
      Task.async(fn ->
        Helyx.Test.WireClient.request(client, "w4", "changes.wait", %{
          "after" => %{"boot" => boot, "revs" => %{}},
          "wait_ms" => 5_000
        })
      end)

    Process.sleep(30)
    assert :ok = Changes.touch(core, "app.contacts")

    assert %{
             "ok" => true,
             "result" => %{
               "boot" => ^boot,
               "revs" => %{"app.contacts" => 1},
               "changed" => true
             }
           } = Task.await(wait_task, 5_000)
  end
end
