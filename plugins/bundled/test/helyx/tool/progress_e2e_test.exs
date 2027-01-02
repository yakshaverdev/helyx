defmodule Helyx.Tool.ProgressE2ETest do
  use ExUnit.Case, async: true

  alias Helyx.Message.ToolCall
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir

  defmodule ScriptProvider do
    use Helyx.Provider.Loop

    @impl Helyx.Provider
    def id, do: "e2e_prog"

    @impl Helyx.Provider.Loop
    def stream(model, _context, opts) do
      case :persistent_term.get({__MODULE__, opts[:core], model}, nil) do
        %{counter: ref, turns: turns} ->
          idx = :atomics.add_get(ref, 1, 1)
          reply = Enum.at(turns, idx - 1, ["done"])
          {:ok, to_events(reply)}

        nil ->
          {:ok, [text_delta: "ok", done: %{stop_reason: :end_turn, usage: nil}]}
      end
    end

    def script(core, model, turns) do
      :persistent_term.put(
        {__MODULE__, core, model},
        %{counter: :atomics.new(1, []), turns: turns}
      )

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

  defmodule EchoTool do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "slow_echo"
    @impl true
    def description, do: "Echoes text after a short pause."
    @impl true
    def parameters, do: %{"type" => "object", "properties" => %{"v" => %{"type" => "string"}}}

    @impl true
    def run(%{"v" => v}, _cwd) do
      Process.sleep(180)
      {:ok, "echo:" <> v}
    end
  end

  test "Bash and Codemode stream tool_execution_update frames over WebSocket before tool_execution_end",
       %{tmp_dir: dir} do
    core = :"e2e_prog_core_#{System.unique_integer([:positive])}"
    model = "ep_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core,
       name: core,
       sessions_dir: dir,
       plugins: [ScriptProvider, Helyx.Tool.Bash, Helyx.Tool.Codemode, EchoTool]}
    )

    on_exit(fn -> ScriptProvider.cleanup(core, model) end)

    ws = start_supervised!({WebSocket, core: core, port: 0})
    port = WebSocket.port(ws)

    ScriptProvider.script(core, model, [
      [
        %ToolCall{
          id: "c_bash",
          name: "bash",
          arguments: %{"command" => "echo live_step_1; sleep 0.25; echo live_step_2"}
        }
      ],
      ["Bash complete."],
      [
        %ToolCall{
          id: "c_cm",
          name: "codemode",
          arguments: %{
            "code" => """
            const a = await call("slow_echo", { v: "one" });
            const b = await call("slow_echo", { v: "two" });
            return a + "+" + b;
            """
          }
        }
      ],
      ["Codemode complete."],
      [
        %ToolCall{
          id: "c_burst",
          name: "bash",
          arguments: %{
            "command" => "head -c 33554432 /dev/zero | tr '\\000' '\\200'; printf '\\nDONE\\n'",
            "timeout" => 5
          }
        }
      ],
      ["Burst complete."]
    ])

    sock = Client.open(port)
    on_exit(fn -> :gen_tcp.close(sock) end)

    %{"session" => sid} = req(sock, "1", "start", %{"cwd" => dir, "model" => "e2e_prog/#{model}"})
    %{"sub" => sub} = req(sock, "2", "subscribe", %{"session" => sid})

    # 1. Bash streams live stdout tail in tool_execution_update frames before tool_execution_end.
    _ = req(sock, "3", "prompt", %{"session" => sid, "text" => "run bash"})
    bash_events = collect_ws_until(sock, sub, "turn_end")

    bash_updates =
      for %{"type" => "tool_execution_update", "data" => d} <- bash_events,
          d["call_id"] == "c_bash",
          do: d

    assert bash_updates != []
    assert Enum.all?(bash_updates, &(&1["tool"] == "bash"))
    assert Enum.any?(bash_updates, &(&1["text"] =~ "live_step_1"))

    bash_end = Enum.find(bash_events, &(&1["type"] == "tool_execution_end"))
    assert bash_end["data"]["message"]["tool_call_id"] == "c_bash"

    # 2. Codemode streams live code_trace ui_blocks in tool_execution_update frames.
    _ = req(sock, "4", "prompt", %{"session" => sid, "text" => "run codemode"})
    cm_events = collect_ws_until(sock, sub, "turn_end")

    cm_updates =
      for %{"type" => "tool_execution_update", "data" => d} <- cm_events,
          d["call_id"] == "c_cm",
          do: d

    assert cm_updates != []

    assert Enum.any?(cm_updates, fn d ->
             match?([%{"kind" => "code_trace", "total" => n} | _] when n >= 1, d["ui_blocks"])
           end)

    # 3. 32 MiB invalid-UTF-8 (0x80) Bash burst stays coalesced and completes cleanly.
    _ = req(sock, "5", "prompt", %{"session" => sid, "text" => "run burst"})
    burst_events = collect_ws_until(sock, sub, "turn_end")

    burst_end = Enum.find(burst_events, &(&1["type"] == "tool_execution_end"))
    assert burst_end["data"]["message"]["tool_call_id"] == "c_burst"
    assert burst_end["data"]["message"]["is_error"] == false

    assert Enum.any?(burst_end["data"]["message"]["content"], fn block ->
             is_binary(block["text"]) and block["text"] =~ "DONE"
           end)

    burst_updates =
      for %{"type" => "tool_execution_update", "data" => d} <- burst_events,
          d["call_id"] == "c_burst",
          do: d

    assert burst_updates != []
    assert length(burst_updates) <= 20

    assert Enum.all?(burst_updates, fn d ->
             is_binary(d["text"]) and String.valid?(d["text"]) and byte_size(d["text"]) <= 16_384
           end)

    # 4. Producer hot path stays O(1) per chunk with no per-chunk UTF-8 repair (deterministic via reductions).
    table = Helyx.Session.Progress.new_table()

    Process.put(:helyx_progress, %{
      session: self(),
      table: table,
      token: make_ref(),
      flag: :atomics.new(1, signed: false)
    })

    try do
      chunk = String.duplicate(<<0xFF>>, 400)
      {:reductions, r0} = Process.info(self(), :reductions)

      Enum.reduce(1..2_000, %Helyx.Tool.Bash.Out{}, fn _, acc ->
        Helyx.Tool.Bash.add(acc, chunk)
      end)

      {:reductions, r1} = Process.info(self(), :reductions)
      assert r1 - r0 < 5_000_000
    after
      Process.delete(:helyx_progress)
      :ets.delete(table)
    end
  end

  defp req(sock, id, op, params) do
    :ok = Client.send_frame(sock, %{"type" => "req", "id" => id, "op" => op, "params" => params})
    wait_res(sock, id)
  end

  defp wait_res(sock, id) do
    case Client.recv(sock) do
      {:frame, %{"type" => "res", "id" => ^id, "ok" => true, "result" => result}} -> result
      {:frame, _other} -> wait_res(sock, id)
    end
  end

  defp collect_ws_until(sock, sub, stop_type, acc \\ []) do
    case Client.recv(sock) do
      {:frame, %{"type" => "event", "sub" => ^sub, "event" => %{"type" => ^stop_type} = ev}} ->
        Enum.reverse([ev | acc])

      {:frame, %{"type" => "event", "sub" => ^sub, "event" => ev}} ->
        collect_ws_until(sock, sub, stop_type, [ev | acc])

      {:frame, _other} ->
        collect_ws_until(sock, sub, stop_type, acc)
    end
  end
end
