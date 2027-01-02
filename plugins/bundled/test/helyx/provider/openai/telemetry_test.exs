defmodule Helyx.Provider.OpenAI.TelemetryTest do
  # The seam of the attempt event: `stream/3` on the plugin module with Req's
  # test adapter, so nothing touches the network. Not async: the tests
  # mutate OPENCODE_API_KEY and the :openai_req_options app env, and a
  # telemetry handler is global.
  use ExUnit.Case, async: false

  alias Plug.Conn

  defmodule Gateway do
    @moduledoc false
    use Helyx.Provider.OpenAI,
      id: "opencode-go",
      base_url: "https://opencode.ai/zen/go/v1",
      key_env: "OPENCODE_API_KEY",
      headers: [{"x-opencode-session", :session_id}],
      catalog: "opencode-go"
  end

  @event [:helyx, :provider, :attempt]
  @keys [:attempt, :decision, :error, :model, :provider, :status, :wait_ms]
  @ok_sse ~s(data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}\n\n) <>
            "data: [DONE]\n\n"

  setup do
    System.put_env("OPENCODE_API_KEY", "test-key")
    id = {__MODULE__, System.unique_integer([:positive])}
    :ok = :telemetry.attach(id, @event, &__MODULE__.send_attempt/4, %{test: self()})

    on_exit(fn ->
      :telemetry.detach(id)
      System.delete_env("OPENCODE_API_KEY")
      Application.delete_env(:helyx_plugins, :openai_req_options)
    end)
  end

  @doc false
  def send_attempt(event, measurements, metadata, %{test: test}),
    do: send(test, {:attempt, event, measurements, metadata})

  defp ok,
    do: &(&1 |> Conn.put_resp_content_type("text/event-stream") |> Conn.send_resp(200, @ok_sse))

  defp err(status, headers \\ []),
    do: &(&1 |> Conn.merge_resp_headers(headers) |> Conn.send_resp(status, "busy"))

  # Answers attempt n with the nth handler, and later attempts with the last.
  defp sequence(handlers) do
    count = :counters.new(1, [])

    Application.put_env(:helyx_plugins, :openai_req_options,
      plug: fn conn ->
        :counters.add(count, 1, 1)
        Enum.at(handlers, :counters.get(count, 1) - 1, List.last(handlers)).(conn)
      end
    )
  end

  defp run_stream(handlers, opts \\ []) do
    model = opts[:model] || "m"
    ctx = opts[:context] || %Helyx.Context{messages: [Helyx.Message.user("hi")]}
    sequence(handlers)
    {:ok, stream} = Gateway.stream(model, ctx, session_id: "s")
    {Enum.to_list(stream), drain_attempts()}
  end

  defp drain_attempts do
    receive do
      {:attempt, @event, measurements, metadata} -> [{measurements, metadata} | drain_attempts()]
    after
      0 -> []
    end
  end

  defp assert_stream(events, :ok, label) do
    assert match?([{:text_delta, "ok"}, {:done, _}], events), label
  end

  defp assert_stream(events, :error, label), do: assert(match?([{:error, _}], events), label)
  defp assert_stream(events, {:exact, want}, label), do: assert(events == want, label)

  defp assert_case(label, handlers, outcome, expected) do
    {events, attempts} = run_stream(handlers)
    assert_stream(events, outcome, "#{label}: #{inspect(events)}")
    assert length(attempts) == length(expected), "#{label}: #{inspect(attempts)}"

    for {{meas, meta}, want} <- Enum.zip(attempts, expected) do
      ctx = "#{label} attempt #{want.attempt}: #{inspect({meas, meta})}"
      assert match?(%{duration: d} when is_integer(d) and d >= 0, meas), ctx
      assert Map.keys(meas) == [:duration], ctx
      assert meta |> Map.keys() |> Enum.sort() == @keys, ctx
      assert Map.take(meta, Map.keys(want)) == want, ctx
    end
  end

  test "200 emits duration, exact seven-key metadata, and never leaks prompt content" do
    marker = "marker-#{System.unique_integer([:positive])}"
    ctx = %Helyx.Context{system: [marker], messages: [Helyx.Message.user(marker)]}

    {events, [{%{duration: duration}, metadata}]} =
      run_stream([ok()], model: "kimi-k2", context: ctx)

    assert [{:text_delta, "ok"}, {:done, _}] = events
    assert is_integer(duration) and duration >= 0

    assert metadata == %{
             provider: "opencode-go",
             model: "kimi-k2",
             attempt: 0,
             status: 200,
             error: nil,
             decision: :ok,
             wait_ms: nil
           }

    assert metadata |> Map.keys() |> Enum.sort() == @keys
    refute metadata |> inspect() |> String.contains?(marker)
  end

  test "retries, server waits, give-up, failures, and transport errors emit decisions" do
    assert_case("429 then 200", [err(429, [{"retry-after-ms", "1"}]), ok()], :ok, [
      %{attempt: 0, status: 429, error: nil, decision: :wait, wait_ms: 1},
      %{attempt: 1, status: 200, error: nil, decision: :ok, wait_ms: nil}
    ])

    assert_case(
      "429 too_long",
      [err(429, [{"retry-after-ms", "60001"}])],
      {:exact, [{:error, {:retry_after_over_limit, 429, 60_001}}]},
      [%{attempt: 0, status: 429, error: nil, decision: :too_long, wait_ms: 60_001}]
    )

    waits = for i <- 0..2, do: %{attempt: i, status: 503, decision: :wait}

    assert_case(
      "503 give_up",
      [err(503, [{"retry-after-ms", "0"}])],
      :error,
      waits ++ [%{attempt: 3, status: 503, decision: :give_up, wait_ms: nil}]
    )

    assert_case("400 fail", [err(400)], :error, [
      %{attempt: 0, status: 400, error: nil, decision: :fail, wait_ms: nil}
    ])

    assert_case("transport error", [&Req.Test.transport_error(&1, :econnrefused), ok()], :ok, [
      %{attempt: 0, status: nil, error: :econnrefused, decision: :wait},
      %{attempt: 1, status: 200, error: nil, decision: :ok, wait_ms: nil}
    ])
  end
end
