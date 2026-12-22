defmodule Helyx.Provider.OpenAI.OutputLimitTest do
  # The session's `:max_output_tokens` in the body of the OpenAI wire
  # format, in the field that the endpoint names
  # (docs/features/output-limit.md). Req's plug adapter stands in for the
  # server; nothing here touches the network. Not async: the tests set the
  # :openai_req_options app env.
  use ExUnit.Case, async: false

  import Helyx.Test.Events, only: [collect_until: 1, messages: 1, of_type: 2]

  alias Helyx.Provider.OpenAI.Endpoint
  alias Helyx.Session
  alias Plug.Conn

  @moduletag :tmp_dir

  # Servers for the older (:max_tokens) and default (:max_completion_tokens)
  # fields, with no key.
  defmodule Old do
    @moduledoc false
    use Helyx.Provider.OpenAI,
      id: "old",
      base_url: "http://localhost:11434/v1",
      max_tokens_field: :max_tokens
  end

  defmodule New do
    @moduledoc false
    use Helyx.Provider.OpenAI, id: "new", base_url: "http://localhost:11434/v1"
  end

  @ok [%{choices: [%{delta: %{content: "ok"}, finish_reason: "stop"}]}, "[DONE]"]

  setup do
    on_exit(fn -> Application.delete_env(:helyx_plugins, :openai_req_options) end)
    core = :"core_#{System.unique_integer([:positive])}"
    plugins = [Old, New, Helyx.Provider.Fake, Helyx.Provider.ClaudeCode, Helyx.Provider.Codex]
    start_supervised!({Helyx.Core, name: core, plugins: plugins})
    %{core: core}
  end

  defp delta(delta, finish \\ nil), do: %{choices: [%{delta: delta, finish_reason: finish}]}

  # Each request body goes to the test; the replies are the lists of
  # `replies` as SSE, one for each request, the last one again.
  defp stub(replies) do
    test = self()
    count = :counters.new(1, [])

    plug = fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)
      send(test, {:body, JSON.decode!(body)})
      :counters.add(count, 1, 1)
      chunks = Enum.at(replies, :counters.get(count, 1) - 1, List.last(replies))

      sse =
        Enum.map_join(chunks, &"data: #{if is_binary(&1), do: &1, else: JSON.encode!(&1)}\n\n")

      conn |> Conn.put_resp_content_type("text/event-stream") |> Conn.send_resp(200, sse)
    end

    Application.put_env(:helyx_plugins, :openai_req_options, plug: plug)
  end

  defp turn(core, dir, model, opts) do
    {:ok, session} = Session.start(core, [model: model, cwd: dir] ++ opts)
    {:ok, _snapshot, _ref} = Session.subscribe(session)
    :ok = Session.prompt(session, "hi")
    events = collect_until(:turn_end)
    assert_received {:body, body}
    {events, body}
  end

  test "enforces token-limit wire fields and length cut", %{core: core, tmp_dir: dir} do
    stub([@ok])

    for {model, limit, present, absent} <- [
          {"new/m", 5, "max_completion_tokens", "max_tokens"},
          {"old/m", 2_147_483_647, "max_tokens", "max_completion_tokens"}
        ] do
      {_events, body} = turn(core, dir, model, max_output_tokens: limit)
      assert body[present] == limit, model
      refute Map.has_key?(body, absent), model
    end

    for model <- ["new/m", "old/m"], opts <- [[], [max_output_tokens: nil]] do
      {_events, body} = turn(core, dir, model, opts)
      assert body |> Map.keys() |> Enum.sort() == ~w(messages model stream stream_options), model
    end

    stub([
      [
        delta(%{content: "Reading"}),
        delta(%{tool_calls: [%{index: 0, id: "c1", function: %{name: "read", arguments: "{}"}}]}),
        delta(%{}, "length"),
        "[DONE]"
      ],
      @ok
    ])

    {events, body} = turn(core, dir, "new/m", max_output_tokens: 3)
    assert body["max_completion_tokens"] == 3
    # The next model call of the turn carries the limit too.
    assert_received {:body, %{"max_completion_tokens" => 3}}

    assert [%{role: :user}, cut, last] = messages(events)
    assert {cut.stop_reason, last.stop_reason} == {:max_tokens, :end_turn}
    assert [%{message: result}] = of_type(events, :tool_execution_end)
    assert %{role: :tool_result, tool_call_id: "c1", is_error: true} = result
    assert Helyx.Message.text(result) == "tool call not run: the reply was cut at the token limit"
  end

  test "rejects unsupported providers and bad fields", %{core: core, tmp_dir: dir} do
    for model <- ["fake/echo", "claude-code/sonnet", "codex/gpt-5"] do
      [id, _] = String.split(model, "/")
      got = Session.start(core, model: model, cwd: dir, max_output_tokens: 5)
      assert got == {:error, {:max_output_tokens_unsupported, id}}, model
    end

    for bad <- [:foo, "max_tokens", nil] do
      assert_raise ArgumentError, ~r/max_tokens_field/, fn ->
        Endpoint.new!(id: "x", base_url: "http://localhost", max_tokens_field: bad)
      end
    end
  end
end
