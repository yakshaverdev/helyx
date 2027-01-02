defmodule Helyx.Session.ToolProgressTest do
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]

  alias Helyx.{Event, Message, Session, Sessions}
  alias Helyx.Message.ToolCall
  alias Helyx.Session.Progress

  @moduletag :tmp_dir

  defmodule CaptureProvider do
    use Helyx.Provider.Loop

    @impl Helyx.Provider
    def id, do: "prog_cap"

    @impl Helyx.Provider.Loop
    def stream(model, context, opts) do
      case :persistent_term.get({__MODULE__, opts[:core], model}, nil) do
        {test_pid, replies} ->
          send(test_pid, {:provider_context, context})
          idx = :atomics.add_get(replies.counter, 1, 1)
          reply = Enum.at(replies.turns, idx - 1, ["done"])
          {:ok, to_events(reply)}

        nil ->
          {:ok, [text_delta: "ok", done: %{stop_reason: :end_turn, usage: nil}]}
      end
    end

    def script(core, model, turns) do
      ref = :atomics.new(1, [])
      :persistent_term.put({__MODULE__, core, model}, {self(), %{counter: ref, turns: turns}})
      :ok
    end

    def cleanup(core, model), do: :persistent_term.erase({__MODULE__, core, model})

    defp to_events(items) do
      events =
        Enum.map(items, fn
          %ToolCall{} = tc -> {:tool_call, tc}
          text when is_binary(text) -> {:text_delta, text}
        end)

      stop = if Enum.any?(items, &match?(%ToolCall{}, &1)), do: :tool_use, else: :end_turn
      events ++ [{:done, %{stop_reason: stop, usage: nil}}]
    end
  end

  defmodule StreamTool do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "stream_tool"
    @impl true
    def description, do: "Emits progressive updates during execution."
    @impl true
    def parameters, do: %{"type" => "object"}

    @impl true
    def run(%{"mode" => "steps"}, _cwd) do
      :ok =
        Helyx.Tool.progress(
          text: "step 1",
          ui_blocks: [%{"kind" => "note", "text" => "PHASE_1"}]
        )

      Process.sleep(200)
      # Split multi-byte UTF-8 ("é" = <<0xC3, 0xA9>>) across two :append chunks.
      :ok = Helyx.Tool.progress(append: <<"\nstep 2 ", 0xC3>>)
      :ok = Helyx.Tool.progress(append: <<0xA9>>)
      Process.sleep(200)
      {:ok, "FINAL_RESULT"}
    end

    def run(%{"mode" => "large_binary"}, _cwd) do
      huge = String.duplicate("a", 2 * 1_048_576) <> "TAIL_MARKER"
      # Also slice a small sub-binary from `huge` into top-level and nested ui_blocks fields.
      slice = binary_part(huge, byte_size(huge) - 64, 64)

      :ok =
        Helyx.Tool.progress(
          text: huge,
          ui_blocks: [%{"kind" => "note", "text" => slice, "meta" => %{"detail" => slice}}]
        )

      Process.sleep(50)
      {:ok, "large_done"}
    end

    def run(%{"mode" => "flood"}, _cwd) do
      # Flood 5,000 updates (> 100 KiB of multi-byte UTF-8) in a tight loop.
      for i <- 1..5_000 do
        :ok = Helyx.Tool.progress(append: "line-#{i}-é\n")
      end

      Process.sleep(200)
      {:ok, "flood_done"}
    end

    def run(%{"mode" => "nested_parent"}, _cwd) do
      ref = Helyx.Tool.start_call("stream_tool", %{"mode" => "nested_child"})

      receive do
        {^ref, {:ok, text}} -> {:ok, "parent:" <> text}
      after
        5_000 -> {:error, "nested timeout"}
      end
    end

    def run(%{"mode" => "nested_child"}, _cwd) do
      :ok = Helyx.Tool.progress(text: "child_running")
      Process.sleep(50)
      {:ok, "child_done"}
    end

    def run(%{"mode" => "abort_wait", "notify" => key}, _cwd) do
      pid = :persistent_term.get({__MODULE__, key})
      :ok = Helyx.Tool.progress("before_abort")
      send(pid, :progress_sent)

      Stream.iterate(1, &(&1 + 1))
      |> Enum.each(fn i ->
        :ok = Helyx.Tool.progress("spin-#{i}")
      end)

      {:ok, "unreachable"}
    end

    def run(%{"mode" => "bg_detach"}, _cwd) do
      {:ok, _place} = Helyx.Tool.background()
      :ok = Helyx.Tool.progress("before_detach")
      :ok = Helyx.Tool.started("detached_ok")
      # Post-detach progress must be a clean no-op and never emit an event.
      :ok = Helyx.Tool.progress("AFTER_DETACH_SHOULD_NOT_EMIT")
      Process.sleep(200)
      {:ok, "bg_finished"}
    end

    def run(%{"mode" => "bad_args"}, _cwd) do
      assert_raise ArgumentError, fn -> Helyx.Tool.progress(text: "a", append: "b") end
      assert_raise ArgumentError, fn -> Helyx.Tool.progress(unknown: "x") end
      assert_raise ArgumentError, fn -> Helyx.Tool.progress(ui_blocks: [%{"kind" => "note"}]) end
      {:ok, "validated"}
    end
  end

  test "emits coalesced bounded updates, supports nested parent_call_id, never persists or leaks to model, and ignores late/aborted/detached progress",
       %{tmp_dir: dir} do
    # Calling Helyx.Tool.progress/1 outside a tool Task is a no-op for valid input,
    # and still validates bad arguments.
    assert :ok = Helyx.Tool.progress("outside_call")
    assert_raise ArgumentError, fn -> Helyx.Tool.progress(unknown: "x") end

    # Repeated 0x80 continuation bytes repair to non-empty valid UTF-8 instead of collapsing to "".
    cont_tail = Progress.tail_utf8(String.duplicate(<<0x80>>, 32_768))
    assert cont_tail != ""
    assert String.valid?(cont_tail)
    assert byte_size(cont_tail) <= Progress.max_text_bytes()

    core = :"prog_core_#{System.unique_integer([:positive])}"
    model = "pm_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core, name: core, sessions_dir: dir, plugins: [CaptureProvider, StreamTool]}
    )

    on_exit(fn -> CaptureProvider.cleanup(core, model) end)

    # 1. Steps + UI blocks, flood coalescing, nested parent_call_id, and bad args validation.
    CaptureProvider.script(core, model, [
      [%ToolCall{id: "c_steps", name: "stream_tool", arguments: %{"mode" => "steps"}}],
      ["Steps done."],
      [%ToolCall{id: "c_large", name: "stream_tool", arguments: %{"mode" => "large_binary"}}],
      ["Large done."],
      [%ToolCall{id: "c_flood", name: "stream_tool", arguments: %{"mode" => "flood"}}],
      ["Flood done."],
      [%ToolCall{id: "c_nested", name: "stream_tool", arguments: %{"mode" => "nested_parent"}}],
      ["Nested done."],
      [%ToolCall{id: "c_bg", name: "stream_tool", arguments: %{"mode" => "bg_detach"}}],
      ["BG done."],
      [%ToolCall{id: "c_bad", name: "stream_tool", arguments: %{"mode" => "bad_args"}}],
      ["Bad done."]
    ])

    {:ok, session} = Session.start(core, model: "prog_cap/#{model}", sessions_dir: dir)
    {:ok, _snap, ref} = Session.subscribe(session)

    # 1a. Multi-step text + ui_blocks updates arrive before tool_execution_end, never reach model.
    assert :ok = Session.prompt(session, "run steps")
    events1 = collect_until(:turn_end)

    updates1 = of_type(events1, :tool_execution_update)
    assert length(updates1) >= 2
    assert Enum.all?(updates1, &(&1.call_id == "c_steps" and &1.tool == "stream_tool"))
    assert hd(updates1).text == "step 1"
    assert hd(updates1).ui_blocks == [%{"kind" => "note", "text" => "PHASE_1"}]
    # Split multi-byte UTF-8 ("é") across two :append chunks reassembles without corruption.
    assert List.last(updates1).text == "step 1\nstep 2 é"

    # Ordering: every update precedes tool_execution_end.
    end_idx = Enum.find_index(events1, &(&1.type == :tool_execution_end))

    last_upd_idx =
      events1
      |> Enum.with_index()
      |> Enum.filter(&(elem(&1, 0).type == :tool_execution_update))
      |> List.last()
      |> elem(1)

    assert last_upd_idx < end_idx

    # Provider context never receives ephemeral progress text or ui_blocks.
    assert_received {:provider_context, _ctx_1a}
    assert_received {:provider_context, ctx_1b}
    tool_msg = Enum.find(ctx_1b.messages, &(&1.tool_call_id == "c_steps"))
    assert Message.text(tool_msg) == "FINAL_RESULT"
    refute Message.text(tool_msg) =~ "step 1"
    refute Message.text(tool_msg) =~ "PHASE_1"

    # 1a-ii. Emitted 16 KiB tail owns a compact binary and does NOT retain a 2 MiB parent binary.
    assert :ok = Session.prompt(session, "run large")
    events_large = collect_until(:turn_end)
    assert_received {:provider_context, _}
    assert_received {:provider_context, _}

    [large_update | _] = of_type(events_large, :tool_execution_update)
    assert String.ends_with?(large_update.text, "TAIL_MARKER")
    assert byte_size(large_update.text) <= Progress.max_text_bytes()
    assert :binary.referenced_byte_size(large_update.text) <= Progress.max_text_bytes()

    [%{"text" => block_text, "meta" => %{"detail" => nested_detail}}] = large_update.ui_blocks
    assert :binary.referenced_byte_size(block_text) <= 1_024
    assert :binary.referenced_byte_size(nested_detail) <= 1_024

    # 1b. Flood of 5,000 updates coalesces to a handful of bounded valid-UTF-8 tails keeping latest line.
    assert :ok = Session.prompt(session, "run flood")
    events2 = collect_until(:turn_end)
    assert_received {:provider_context, _}
    assert_received {:provider_context, _}

    updates2 = of_type(events2, :tool_execution_update)
    assert updates2 != []
    assert length(updates2) <= 10

    for u <- updates2 do
      assert String.valid?(u.text)
      assert byte_size(u.text) <= Progress.max_text_bytes()
    end

    assert List.last(updates2).text =~ "line-5000-é"

    # 1c. Nested call progress carries parent_call_id == root call id.
    assert :ok = Session.prompt(session, "run nested")
    events3 = collect_until(:turn_end)
    assert_received {:provider_context, _}
    assert_received {:provider_context, _}

    updates3 = of_type(events3, :tool_execution_update)
    assert [%{parent_call_id: "c_nested", tool: "stream_tool", text: "child_running"}] = updates3

    # 1d. Background detach stops progress emission cleanly.
    assert :ok = Session.prompt(session, "run bg")
    events4 = collect_until(:turn_end)
    assert_received {:provider_context, _}
    assert_received {:provider_context, _}

    updates4 = of_type(events4, :tool_execution_update)
    refute Enum.any?(updates4, &(&1[:text] =~ "AFTER_DETACH_SHOULD_NOT_EMIT"))

    # 1e. Invalid arguments raise inside running call and tool returns {:ok, "validated"}.
    assert :ok = Session.prompt(session, "run bad")
    events5 = collect_until(:turn_end)
    assert_received {:provider_context, _}
    assert_received {:provider_context, _}
    [%{message: bad_msg}] = of_type(events5, :tool_execution_end)
    assert bad_msg.is_error == false
    assert Message.text(bad_msg) == "validated"

    # 2. Aborting a continuously publishing tool stops progress immediately, leaves 0 ETS slots, and ignores late ticks.
    key = "abort_#{System.unique_integer([:positive])}"
    :persistent_term.put({StreamTool, key}, self())
    on_exit(fn -> :persistent_term.erase({StreamTool, key}) end)

    CaptureProvider.script(core, model, [
      [
        %ToolCall{
          id: "c_abort",
          name: "stream_tool",
          arguments: %{"mode" => "abort_wait", "notify" => key}
        }
      ]
    ])

    assert :ok = Session.prompt(session, "run abort")
    assert_receive :progress_sent, 5_000
    assert :ok = Session.abort(session)
    _abort_events = collect_until(:turn_end)
    # Verify the session's progress ETS table has 0 leaked slots after abort.
    server_pid = Session.pid(session)

    owned_progress_tables =
      Enum.filter(:ets.all(), fn tab ->
        :ets.info(tab, :owner) == server_pid and :ets.info(tab, :name) == :helyx_tool_progress
      end)

    assert [progress_tab] = owned_progress_tables
    assert :ets.info(progress_tab, :size) == 0

    # Sending stale internal messages after abort must never emit updates.
    send(server_pid, {:tool_progress, make_ref()})
    send(server_pid, {:tool_progress_flush, make_ref()})
    refute_receive {:helyx_event, %Event{type: :tool_execution_update}}, 200

    # 3. Stop and resume from SQLite: zero progress events persisted in transcript.
    Process.demonitor(ref, [:flush])
    :ok = Sessions.stop(session)
    {:ok, resumed, :started} = Session.resume(core, id: session.id, sessions_dir: dir)
    {:ok, snap_after, ref_after} = Session.subscribe(resumed)
    Process.demonitor(ref_after, [:flush])

    resumed_step = Enum.find(snap_after.messages, &(&1.tool_call_id == "c_steps"))
    assert Message.text(resumed_step) == "FINAL_RESULT"
    assert resumed_step.ui_blocks == []
    :ok = Sessions.stop(resumed)
  end
end
