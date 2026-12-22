defmodule CodingAgentTest do
  # The TUI needs a terminal, so the test drives the same wiring headless.
  use ExUnit.Case, async: true

  import Helyx.Test.Events

  alias Helyx.Message
  alias Helyx.Session

  test "plugins boot Core, register coding and device tools, and run a tool-call turn" do
    refute CodingAgent.Tool.DeviceList in CodingAgent.plugins()

    core = :"agent_core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: CodingAgent.plugins(device_nodes: true)})

    names = ~w(device_list device_open device_screenshot node_invoke preview)
    assert {:ok, tools} = Helyx.Tool.specs(core, names)
    assert Enum.map(tools, fn {_tool, spec} -> spec.name end) == names

    call = %Message.ToolCall{id: "c1", name: "bash", arguments: %{"command" => "echo hi"}}
    :ok = Helyx.Provider.Fake.script(core, "task", [["Running.", call], ["Done."]])

    {:ok, session} = Session.start(core, model: "fake/task")
    {:ok, _, _} = Session.subscribe(session)
    :ok = Session.prompt(session, "run it")

    events = collect_until(:turn_end)
    assert [%{message: result}] = of_type(events, :tool_execution_end)
    assert Message.text(result) =~ "hi"
    assert Message.text(List.last(messages(events))) == "Done."
  end

  test "error_text formats start, session, attach, and wire errors" do
    start_errors = [
      {:not_found, "no saved session for this directory; start one without --resume"},
      {:eacces, "permission denied"},
      {:queue_full, ":queue_full"},
      {:too_large, "over the request bound"},
      {:too_many_sessions, "the server runs as many sessions as it can"},
      {:timeout, "no answer from the server"},
      {:busy, "too many requests wait"},
      {:closed, "no connection to the server"},
      {:failed, "the server failed"},
      {:invalid_cwd, "the directory is not UTF-8 or holds a NUL byte"},
      {{:tool_unavailable, "bash", "perl not found"},
       "the bash tool is not available: perl not found"},
      {{:terminal_init_failed, "no tty"}, "the terminal did not start: no tty"},
      {{:invalid_model_ref, "x"}, "the model ref is not valid; use provider/model"},
      {{:unknown_provider, "nope"}, ~s(no provider has the id "nope")},
      {{:invalid_option, :model}, "the model ref is not valid; use provider/model"},
      {{:start_failed, "no\nroom"}, "no room"},
      {{:invalid_provider_id, Acme.Provider.X}, "{:invalid_provider_id, Acme.Provider.X}"}
    ]

    for {reason, expected} <- start_errors do
      assert CodingAgent.error_text(reason) == "could not start the agent: " <> expected,
             inspect(reason)
    end

    whole_line_errors = [
      {{:session_down, :crashed}, "the session crashed and stopped"},
      {{:session_down, :stopped}, "the session stopped"},
      {{:session_down, :slow}, "the client fell behind the session events"},
      {{:attach, "the data folder /x\e[2J is not a directory"},
       "the data folder /x?[2J is not a directory"},
      {{:connection_down, {:shutdown, :broken}}, "the server broke the wire contract"},
      {{:connection_down, :closed},
       "could not subscribe to the session: no connection to the server"}
    ]

    for {reason, expected} <- whole_line_errors do
      assert CodingAgent.error_text(reason) == expected, inspect(reason)
    end
  end

  defmodule LongCheck do
    @moduledoc false
    def check, do: {:error, Process.get(:check_reason)}
  end

  test "error_text caps long and multi-byte reasons at 4000 valid UTF-8 bytes" do
    for char <- ["\u{1D11E}", "\u{202E}"] do
      text =
        CodingAgent.error_text({:duplicate_provider_id, String.duplicate(char, 10_000), [A, B]})

      assert text =~ "{:duplicate_provider_id" and byte_size(text) <= 4000, inspect(char)
      refute text =~ ~r/[\x00-\x1F\x7F]/, inspect(char)
    end

    # The 59-byte prefix leaves 3941 bytes, splitting the 3-byte euro sign so it is dropped.
    reason_text = String.duplicate("a", 3940) <> "€" <> String.duplicate("b", 200_000)
    Process.put(:check_reason, reason_text)
    assert {:error, reason} = Helyx.Tool.check_available([{LongCheck, %{name: "bash"}}])
    text = CodingAgent.error_text(reason)
    assert "could not start the agent: the bash tool is not available: " <> rest = text
    assert byte_size(rest) == 3940 and rest =~ ~r/^a+$/ and String.valid?(text)

    long = CodingAgent.error_text({:start_failed, String.duplicate("9", 10_000)})
    assert "could not start the agent: " <> digits = long
    assert byte_size(long) == 4000 and digits =~ ~r/^9+$/
  end
end
