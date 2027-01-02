defmodule Helyx.Provider.OpenAITest do
  # Provider seam: call stream/3 on the plugin modules with Req's test adapter
  # and recorded response bodies. Nothing here touches the network. The
  # session loop above this seam is covered by the Fake provider tests.
  # Not async: mutates OPENCODE_API_KEY, :openai_req_options, and Req :default_options.
  use ExUnit.Case, async: false

  alias Helyx.{Context, Core, Message, Provider, ProviderError, Usage}
  alias Helyx.Message.{Text, Thinking, ToolCall}
  alias Helyx.Provider.OpenAI
  alias Helyx.Provider.OpenAI.Endpoint
  alias Plug.Conn

  # An endpoint of a product: a local server with no key.
  defmodule Local do
    @moduledoc false
    use Helyx.Provider.OpenAI, id: "local", base_url: "http://localhost:11434/v1"
  end

  # A test endpoint with a key, session header, and catalog.
  defmodule Gateway do
    @moduledoc false
    use Helyx.Provider.OpenAI,
      id: "opencode-go",
      base_url: "https://opencode.ai/zen/go/v1",
      key_env: "OPENCODE_API_KEY",
      headers: [{"x-opencode-session", :session_id}],
      catalog: "opencode-go"
  end

  defmodule BinaryTool do
    @moduledoc false
    # A tool whose result is not valid UTF-8, so the composition test below
    # can show the hands deliver text the request encoder accepts.
    @behaviour Helyx.Tool

    @impl true
    def name, do: "binary"
    @impl true
    def description, do: "Returns invalid bytes."
    @impl true
    def parameters, do: %{"type" => "object"}
    @impl true
    def run(_args, _cwd), do: {:ok, <<"a", 255, "b">>}
  end

  setup do
    System.put_env("OPENCODE_API_KEY", "test-key")

    on_exit(fn ->
      System.delete_env("OPENCODE_API_KEY")
      Application.delete_env(:helyx_plugins, :openai_req_options)
    end)
  end

  defp user_agent, do: "helyx/#{Application.spec(:helyx, :vsn)}"
  defp delta(delta, finish \\ nil), do: %{choices: [%{delta: delta, finish_reason: finish}]}
  defp status_error(status), do: http_error(status, "HTTP #{status}")
  defp plug(fun), do: Application.put_env(:helyx_plugins, :openai_req_options, plug: fun)
  defp req_headers(conn, names), do: Enum.map(names, &Conn.get_req_header(conn, &1))

  defp http_error(status, text, id \\ "opencode-go"),
    do: {:error, %ProviderError{provider: id, kind: status, text: text}}

  defp sse(chunks) do
    Enum.map_join(chunks, fn
      chunk when is_binary(chunk) -> "data: #{chunk}\n\n"
      chunk -> "data: #{JSON.encode!(chunk)}\n\n"
    end)
  end

  defp tc_delta(index, opts) do
    {fn_opts, call_opts} = Keyword.split(opts, [:name, :arguments])
    call = Map.new([{:index, index}, {:function, Map.new(fn_opts)} | call_opts])
    delta(%{tool_calls: [call]})
  end

  defp stub(events) do
    test = self()

    plug(fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)
      send(test, {:request, conn, JSON.decode!(body)})
      reply(conn, events)
    end)
  end

  defp reply(conn, events) do
    conn
    |> Conn.put_resp_content_type("text/event-stream")
    |> Conn.send_resp(200, sse(events))
  end

  defp stream_events(mod \\ Gateway, model \\ "m", ctx \\ %Context{}) do
    assert {:ok, stream} = mod.stream(model, ctx, session_id: "s")
    Enum.to_list(stream)
  end

  defp http_events(status, body, mod \\ Gateway) do
    plug(&Conn.send_resp(&1, status, body))
    stream_events(mod)
  end

  defp sse_events(chunks) do
    stub(chunks)
    events = stream_events()
    assert_received {:request, _, _}
    events
  end

  defp start_core(plugins) do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Core, name: core, plugins: plugins})
    core
  end

  test "endpoint modules and configured endpoints register ref prefixes and reject bad configs" do
    Application.put_env(:helyx_plugins, :openai_endpoints, [
      [id: "ollama", base_url: "http://localhost:11434/v1"],
      [id: "groq", base_url: "https://api.groq.com/openai/v1", key_env: "GROQ_API_KEY"]
    ])

    on_exit(fn -> Application.delete_env(:helyx_plugins, :openai_endpoints) end)
    core = start_core([OpenAI, Gateway, Local])

    found = Enum.map(~w(ollama groq opencode-go local), &Provider.find(core, &1))
    assert found == [{:ok, OpenAI}, {:ok, OpenAI}, {:ok, Gateway}, {:ok, Local}]
    assert Provider.find(core, "openai") == {:error, {:unknown_provider, "openai"}}
    assert Provider.find(core, "opencode") == {:error, {:unknown_provider, "opencode"}}
    assert OpenAI.status("ollama") == %{kind: :api, available: true, models: [], model_info: []}

    stub([delta(%{content: "hi"}), delta(%{}, "stop"), "[DONE]"])
    assert {:ok, "hi"} = Helyx.UtilityModel.complete(core, "ollama/llama3", prompt: "p")
    assert_received {:request, conn, %{"model" => "llama3"}}
    assert {conn.host, conn.port} == {"localhost", 11_434}

    assert OpenAI.stream("m", %Context{}, provider_id: "gone", session_id: "s") ==
             {:error, {:unknown_provider, "gone"}}

    # Removing a legacy env endpoint after startup reports unavailable without breaking providers.list.
    Application.put_env(:helyx_plugins, :openai_endpoints, [
      [id: "ollama", base_url: "http://localhost:11434/v1"]
    ])

    {:ok, ws} =
      start_supervised(
        {Helyx.Transport.WebSocket, core: core, ip: {127, 0, 0, 1}, port: 0, token: "t"}
      )

    sock = Helyx.Test.WireClient.open(Helyx.Transport.WebSocket.port(ws), "t")

    assert %{"ok" => true, "result" => %{"providers" => listed}} =
             Helyx.Test.WireClient.request(sock, "p1", "providers.list", %{})

    assert Enum.map(listed, &{&1["id"], &1["available"], &1["reason"]}) == [
             {"ollama", true, nil},
             {"groq", false, "unavailable"},
             {"opencode-go", true, nil},
             {"local", true, nil}
           ]

    dup = [[id: "a", base_url: "http://h"], [id: "a", base_url: "http://g"]]

    for entries <- [:x, [[id: "a/b", base_url: "http://h"]], dup] do
      Application.put_env(:helyx_plugins, :openai_endpoints, entries)
      assert_raise ArgumentError, fn -> OpenAI.ids() end
    end

    Application.put_env(:helyx_plugins, :openai_endpoints, [])
    bad_core = :"core_#{System.unique_integer([:positive])}"

    assert {:error, {:invalid_provider_id, OpenAI}} =
             Core.start_link(name: bad_core, plugins: [OpenAI])
  end

  test "the default endpoints send to their base URL with their key" do
    on_exit(fn -> Enum.each(~w(OPENAI_API_KEY OPENROUTER_API_KEY), &System.delete_env/1) end)
    context = %Context{messages: [Message.user("hi")]}
    assert OpenAI.ids() == ["openai", "openrouter"]

    for {id, env, host, path, model} <- [
          {"openai", "OPENAI_API_KEY", "api.openai.com", "/v1", "gpt-5"},
          {"openrouter", "OPENROUTER_API_KEY", "openrouter.ai", "/api/v1", "openai/gpt-5"}
        ] do
      System.delete_env(env)
      assert %{kind: :api, available: false} = OpenAI.status(id)
      System.put_env(env, "#{id}-key")
      assert %{available: true} = OpenAI.status(id)

      stub([delta(%{content: "ok"}), delta(%{}, "stop"), "[DONE]"])
      assert {:ok, stream} = OpenAI.stream(model, context, provider_id: id, session_id: "s")
      assert {:text_delta, "ok"} in Enum.to_list(stream)
      assert_received {:request, conn, %{"model" => ^model}}
      assert {conn.host, conn.request_path} == {host, path <> "/chat/completions"}
      assert Conn.get_req_header(conn, "authorization") == ["Bearer #{id}-key"]
    end
  end

  test "status gives the sorted catalog models, and an endpoint with no key is available" do
    assert %{kind: :api, available: true, models: models, model_info: info} = Gateway.status()
    assert models != [] and models == Enum.sort(models)
    assert Enum.map(info, & &1.id) == models
    assert Enum.all?(info, &match?(%{billing: :api, effort_levels: [], default_effort: nil}, &1))
    assert Enum.any?(info, &is_integer(&1.context_window))
    assert Local.status() == %{kind: :api, available: true, models: [], model_info: []}
  end

  test "an endpoint option outside its bound fails with its name" do
    good = [id: "x", base_url: "http://h/v1"]
    long = &String.duplicate("a", &1)

    bad = [
      id: ["a/b", "", "a b", :x],
      base_url:
        ["ftp://h/v1", "h/v1", "https://", "http://h/" <> <<255>>] ++
          ["http://h/v1?api-version=1", "http://h/v1#x"],
      key_env: ["", "1X", "A-B", "_" <> long.(256), :x],
      headers:
        [{"x", "y"}, [{"authorization", "x"}], [{"User-Agent", "x"}], [{"a b", "x"}]] ++
          [[{"", "x"}], [{long.(257), "x"}], [{"x", long.(4097)}], [{"x", "a\nb"}]] ++
          [[{"x", "é"}], [{"x", :turn_id}], [{:x, "y"}], List.duplicate({"x", "y"}, 17)],
      catalog: ["", "opencode", :x]
    ]

    for {key, values} <- bad, value <- values do
      assert_raise ArgumentError, ~r/option #{key}:/, fn ->
        Endpoint.new!(Keyword.put(good, key, value))
      end
    end

    # At the limits.
    header = {long.(256), long.(4096)}
    max = [headers: List.duplicate(header, 16), key_env: "_" <> long.(255), catalog: "openai"]
    assert %Endpoint{} = Endpoint.new!(good ++ max)

    assert_raise KeyError, fn -> Endpoint.new!(good ++ [base: "x"]) end
    assert_raise ArgumentError, fn -> Endpoint.new!(base_url: "http://h") end
    assert_raise ArgumentError, fn -> Endpoint.new!(Function.identity(%{id: "x"})) end

    # Through `use`, the compile of the endpoint module fails.
    assert_raise ArgumentError, ~r/option headers:/, fn ->
      Code.compile_quoted(
        quote do
          defmodule Helyx.Provider.OpenAITest.Bad do
            use Helyx.Provider.OpenAI,
              id: "bad",
              base_url: "http://h",
              headers: [{"User-Agent", "x"}]
          end
        end
      )
    end
  end

  test "a streamed text response yields deltas, thinking, usage, done, and handles edge chunks" do
    stub([
      delta(%{role: "assistant", content: ""}),
      delta(%{reasoning_content: "hmm"}),
      delta(%{content: "Hel"}),
      delta(%{content: "lo"}),
      delta(%{}, "stop"),
      %{choices: [], usage: %{prompt_tokens: 12, completion_tokens: 3}},
      "[DONE]"
    ])

    context = %Context{system: ["Be brief."], messages: [Message.user("hi")]}
    assert {:ok, stream} = Gateway.stream("kimi-k2", context, session_id: "s123", turn_id: "t1")
    usage = %Usage{input: 12, output: 3, context_tokens: 15}

    assert Enum.to_list(stream) == [
             {:thinking_delta, "hmm"},
             {:text_delta, "Hel"},
             {:text_delta, "lo"},
             {:done, %{stop_reason: :end_turn, usage: usage}}
           ]

    assert_received {:request, conn, body}
    assert {conn.host, conn.request_path} == {"opencode.ai", "/zen/go/v1/chat/completions"}

    assert req_headers(conn, ~w(authorization x-opencode-session user-agent)) ==
             [["Bearer test-key"], ["s123"], [user_agent()]]

    assert {body["model"], body["stream"], body["stream_options"]} ==
             {"kimi-k2", true, %{"include_usage" => true}}

    assert body["messages"] == [
             %{"role" => "system", "content" => "Be brief."},
             %{"role" => "user", "content" => "hi"}
           ]

    # Core checks the type of a delta (`Helyx.Session.Stream`): a `reasoning` field emits
    # nothing, and a non-string field goes to Core as it is.
    edge = [delta(%{reasoning: "why"}), delta(%{content: 42}), delta(%{content: "ok"}, "stop")]

    assert sse_events(edge ++ ["[DONE]"]) == [
             {:text_delta, 42},
             {:text_delta, "ok"},
             {:done, %{stop_reason: :end_turn, usage: %Usage{}}}
           ]

    # No retry after the first body chunk: a stream dropping before [DONE] yields no done event.
    stub([delta(%{content: "Hel"}), delta(%{}, "stop")])
    assert stream_events(Gateway, "kimi-k2") == [{:text_delta, "Hel"}]
    assert_received {:request, _, _}
    refute_received {:request, _, _}
  end

  test "a streamed tool call is assembled from deltas and oversized integer args stay raw" do
    stub([
      delta(%{content: "Listing."}),
      tc_delta(0, id: "call_1", type: "function", name: "bash", arguments: ""),
      tc_delta(0, arguments: ~s({"comm)),
      tc_delta(0, arguments: ~s(and": "ls"})),
      delta(%{}, "tool_calls"),
      "[DONE]"
    ])

    call = %ToolCall{id: "call_0", name: "bash", arguments: %{"command" => "pwd"}}
    params = %{"type" => "object"}

    assistant = %Message{
      role: :assistant,
      content: [%Thinking{thinking: "I should list."}, %Text{text: "First."}, call]
    }

    msgs = [Message.user("list the files"), assistant, Message.tool_result(call, {:ok, "/repo"})]
    tool = %{name: "bash", description: "Runs a command.", parameters: params}

    assert stream_events(Local, "gpt-5", %Context{messages: msgs, tools: [tool]}) == [
             {:text_delta, "Listing."},
             {:tool_call, %ToolCall{id: "call_1", name: "bash", arguments: %{"command" => "ls"}}},
             {:done, %{stop_reason: :tool_use, usage: %Usage{}}}
           ]

    # No key: no Authorization header. The engine's user agent still goes.
    assert_received {:request, conn, body}
    assert {conn.host, conn.port} == {"localhost", 11_434}
    assert conn.request_path == "/v1/chat/completions"

    assert req_headers(conn, ~w(authorization user-agent x-opencode-session)) ==
             [[], [user_agent()], []]

    tool_fn = %{"name" => "bash", "description" => "Runs a command.", "parameters" => params}
    assert body["tools"] == [%{"type" => "function", "function" => tool_fn}]

    wire_call = %{
      "id" => "call_0",
      "type" => "function",
      "function" => %{"name" => "bash", "arguments" => ~s({"command":"pwd"})}
    }

    assert body["messages"] == [
             %{"role" => "user", "content" => "list the files"},
             %{
               "role" => "assistant",
               "content" => "First.",
               "reasoning_content" => "I should list.",
               "tool_calls" => [wire_call]
             },
             %{"role" => "tool", "tool_call_id" => "call_0", "content" => "/repo"}
           ]

    # 101 digits: one over Helyx.JSON.decode/1's 100-digit integer limit.
    # Unparseable tool-call arguments pass through as raw text so Core rejects the call.
    raw = ~s({"n":#{String.duplicate("9", 101)}})
    {one, two} = String.split_at(raw, 60)
    chunks = [tc_delta(0, id: "c1", name: "bash", arguments: one), tc_delta(0, arguments: two)]
    stub(chunks ++ [delta(%{}, "tool_calls"), "[DONE]"])

    assert [
             {:tool_call, %ToolCall{id: "c1", name: "bash", arguments: ^raw}},
             {:done, %{stop_reason: :tool_use}}
           ] = stream_events(Local, "gpt-5")

    # An SSE chunk containing a 101-digit integer halts cleanly with scrubbed :bad_chunk.
    bad_chunk = ~s({"n":#{String.duplicate("9", 101)}})
    stub([bad_chunk])
    assert [{:error, {:bad_chunk, ""}}] = stream_events(Local, "gpt-5")
  end

  test "a tool result with invalid bytes from the session encodes and sends" do
    core = start_core([Gateway, BinaryTool])
    {:ok, session} = Helyx.Session.start(core, model: "opencode-go/kimi-k2", cwd: File.cwd!())
    {:ok, _, _} = Helyx.Session.subscribe(session)

    test = self()
    req_num = :counters.new(1, [])

    plug(fn conn ->
      {:ok, raw, conn} = Conn.read_body(conn)
      n = :counters.get(req_num, 1) + 1
      :counters.put(req_num, 1, n)
      send(test, {:request, n, JSON.decode!(raw)})

      chunks =
        if n == 1 do
          [
            tc_delta(0, id: "call_1", name: "binary", arguments: "{}"),
            delta(%{}, "tool_calls"),
            "[DONE]"
          ]
        else
          [delta(%{content: "ok"}, "stop"), "[DONE]"]
        end

      conn
      |> Conn.put_resp_content_type("text/event-stream")
      |> Conn.send_resp(200, sse(chunks))
    end)

    :ok = Helyx.Session.prompt(session, "go")
    assert_receive {:request, 2, body}, 5_000

    assert List.last(body["messages"]) ==
             %{"role" => "tool", "tool_call_id" => "call_1", "content" => "a\uFFFDb"}
  end

  # The provider callbacks come from `Helyx.Provider.Loop`; the test
  # process stands in for the provider process.
  test "through the helper, every call goes to Core at once and the results join in call order" do
    stub([
      tc_delta(0, id: "c1", name: "read", arguments: ~s({"a": 1})),
      tc_delta(1, id: "c2", name: "read", arguments: ~s({"c": 1})),
      tc_delta(2, id: "c3", name: "bash", arguments: ~s({"b": 1})),
      delta(%{}, "tool_calls"),
      "[DONE]"
    ])

    {:ok, state} = Gateway.init("kimi-k2", [], session_id: "s1")
    context = %Context{messages: [Message.user("hi")]}
    {:ok, [{:reply, :from, :ok}], state} = Gateway.request({:turn, "t1", context}, :from, state)
    {events, state} = loop_events(state)

    assert [
             {:tool_call, %{id: "c1"}},
             {:tool_call, %{id: "c2"}},
             {:tool_call, %{id: "c3"}},
             {:message_end, :tool_use, %Usage{}},
             {:tool_request, "c1", "read", %{"a" => 1}},
             {:tool_request, "c2", "read", %{"c" => 1}},
             {:tool_request, "c3", "bash", %{"b" => 1}}
           ] = events

    {:ok, [{:reply, :r3, :ok}], state} =
      Gateway.request({:tool_result, "t1", "c3", {:ok, "three"}}, :r3, state)

    {:ok, [{:reply, :r2, :ok}], state} =
      Gateway.request({:tool_result, "t1", "c2", {:error, "two"}}, :r2, state)

    {:ok, [{:reply, :r1, :ok} | actions], _state} =
      Gateway.request({:tool_result, "t1", "c1", {:ok, "one"}}, :r1, state)

    assert actions == [
             {:event, "t1", {:tool_result, "c1", {:ok, "one"}}},
             {:event, "t1", {:tool_result, "c2", {:error, "two"}}},
             {:event, "t1", {:tool_result, "c3", {:ok, "three"}}},
             {:need_context, "t1"}
           ]
  end

  # The events of the model call up to its message end.
  defp loop_events(state, acc \\ []) do
    receive do
      {:request, _conn, _body} ->
        loop_events(state, acc)

      message ->
        {:ok, actions, state} = Gateway.info(message, state)
        acc = acc ++ for {:event, "t1", event} <- actions, do: event

        if Enum.any?(acc, &match?({:message_end, _, _}, &1)),
          do: {acc, state},
          else: loop_events(state, acc)
    after
      Helyx.Test.Events.wait_ms() -> flunk("no message end")
    end
  end

  # Three backoff waits: 0.5, 1, and 2 s, less jitter.
  @tag :slow
  test "a transport error on every attempt is an error event after 3 retries" do
    sequence([&Req.Test.transport_error(&1, :econnrefused)])

    assert [{:error, %Req.TransportError{reason: :econnrefused}}] =
             stream_events(Gateway, "kimi-k2")

    assert attempts() == 4
  end

  describe "retry before the stream starts" do
    @streamed [{:text_delta, "ok"}, {:done, %{stop_reason: :end_turn, usage: %Usage{}}}]
    # The shortest first backoff wait: 0.5 s less 25%.
    @min_backoff_ms 375
    # The date has whole seconds; the margin covers a loaded machine.
    @load_ms 20_000

    test "retryable statuses and transport errors retry up to 3 times; others do not" do
      for status <- [408, 409, 429, 500, 501, 503, 599] do
        assert run_retry([error_reply(status), ok()]) == {@streamed, 2}, "retry #{status}"
      end

      for status <- [400, 401, 404, 422] do
        assert run_retry([error_reply(status)]) == {[status_error(status)], 1}, "no #{status}"
      end

      assert run_retry([error_reply(307, [{"location", "/again"}]), ok()]) ==
               {[status_error(307)], 1}

      assert run_retry([&Req.Test.transport_error(&1, :closed), ok()]) == {@streamed, 2}
      assert run_retry(Enum.map([429, 500, 503], &error_reply/1) ++ [ok()]) == {@streamed, 4}
      assert run_retry([error_reply(429)]) == {[status_error(429)], 4}
    end

    test "retry-after-ms, retry-after seconds/date, limits, and backoff govern retry waits" do
      # retry-after-ms wins over retry-after, and retry-after takes seconds.
      assert run_retry([
               error_reply(503, [{"retry-after-ms", "0"}, {"retry-after", "120"}]),
               error_reply(503, [{"retry-after", "0"}]),
               ok()
             ]) == {@streamed, 3}

      # An invalid retry-after-ms leaves retry-after in force.
      invalid_ms =
        for ms <- ["-1", "1e306", "1.5", "soon", String.duplicate("9", 13)] do
          {"bad ms #{ms}", [error_reply(429, [{"retry-after-ms", ms}, {"retry-after", "120"}])],
           120_000, 1}
        end

      over_limit =
        [
          {"over 60 s", [error_reply(429, [{"retry-after-ms", "60001"}])], 60_001, 1},
          {"12-digit", [error_reply(429, [{"retry-after", String.duplicate("9", 12)}])],
           999_999_999_999_000, 1},
          {"after last retry",
           List.duplicate(error_reply(429), 3) ++ [error_reply(429, [{"retry-after", "120"}])],
           120_000, 4}
        ] ++ invalid_ms

      for {label, handlers, ms, count} <- over_limit do
        expected = {[{:error, {:retry_after_over_limit, 429, ms}}], count}
        assert run_retry(handlers) == expected, label
      end

      date =
        DateTime.utc_now()
        |> DateTime.add(120)
        |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")

      assert {[{:error, {:retry_after_over_limit, 503, ms}}], 1} =
               run_retry([error_reply(503, [{"retry-after", date}])])

      assert ms in (120_000 - @load_ms)..120_000

      started = System.monotonic_time(:millisecond)
      assert run_retry([error_reply(503, [{"retry-after", "soon"}]), ok()]) == {@streamed, 2}
      assert System.monotonic_time(:millisecond) - started >= @min_backoff_ms
    end

    # A wait of exactly 60 s is taken; the interrupt ends it.
    test "an interrupt during a wait ends the turn at once" do
      sequence([error_reply(429, [{"retry-after", "60"}]), ok()])
      {:ok, state} = Gateway.init("m", [], session_id: "s")
      {:ok, _, state} = Gateway.request({:turn, "t1", %Context{}}, :from, state)
      assert_receive {:attempt, 1}, Helyx.Test.Events.wait_ms()
      {:calling, "t1", task, false, []} = state.phase
      ref = task.ref
      # The Task is still in its wait: it sent no result.
      refute_receive {^ref, _}, 100

      assert {:ok, [{:reply, :r, :ok}], _} = Gateway.request({:interrupt, "t1"}, :r, state)
      refute Process.alive?(task.pid)
      refute_received {:attempt, 2}
    end

    test "Req's default options cannot turn on retry, raise on status, or inject auth" do
      defaults = [retry: :transient, retry_log_level: false, http_errors: :raise]
      Application.put_env(:req, :default_options, defaults ++ [auth: {:bearer, "other"}])
      on_exit(fn -> Application.delete_env(:req, :default_options) end)
      assert run_retry([error_reply(429)]) == {[status_error(429)], 4}

      # With no key_env, no auth of Req's default options is sent.
      stub([delta(%{content: "Hi"}, "stop"), "[DONE]"])
      assert {:text_delta, "Hi"} in stream_events(Local)
      assert_received {:request, conn, _body}
      assert Conn.get_req_header(conn, "authorization") == []
    end
  end

  # Answers attempt n with the nth handler, and later attempts with the last.
  defp sequence(handlers) do
    test = self()
    count = :counters.new(1, [])

    plug(fn conn ->
      :counters.add(count, 1, 1)
      n = :counters.get(count, 1)
      send(test, {:attempt, n})
      Enum.at(handlers, n - 1, List.last(handlers)).(conn)
    end)
  end

  defp run_retry(handlers) do
    sequence(handlers)
    {stream_events(), attempts()}
  end

  defp attempts(n \\ 0) do
    receive do
      {:attempt, _} -> attempts(n + 1)
    after
      0 -> n
    end
  end

  defp error_reply(status, headers \\ [{"retry-after-ms", "0"}]),
    do: &(&1 |> Conn.merge_resp_headers(headers) |> Conn.send_resp(status, "busy"))

  defp ok, do: &reply(&1, [delta(%{content: "ok"}, "stop"), "[DONE]"])

  # Gateways report no price or context window, so config and catalog supply them.
  test "config gives window and prices of the ref; a bad entry fails with its key" do
    on_exit(fn -> Application.delete_env(:helyx_plugins, :models) end)
    usage = %{prompt_tokens: 1_000_000, completion_tokens: 1_000_000}
    stub([delta(%{content: "Hi"}, "stop"), %{choices: [], usage: usage}, "[DONE]"])
    entry = [context_window: 262_144, prices: [input: 0.6, output: 2.5]]
    Application.put_env(:helyx_plugins, :models, %{"opencode-go/no-catalog-model" => entry})

    # Explicit config prices the first ref; the endpoint `catalog:` snapshot prices the second.
    for {model, cost} <- [{"no-catalog-model", 3.1}, {"kimi-k2.7-code", 4.95}] do
      assert {:done, %{usage: priced}} = List.last(stream_events(Gateway, model))
      assert %Usage{context_window: 262_144, cost_kind: :list} = priced
      assert_in_delta priced.cost, cost, 1.0e-9
    end

    # With neither config nor catalog, no window/cost is set and the call succeeds.
    assert {:done, %{usage: %Usage{context_window: nil, cost: nil}}} =
             List.last(stream_events(Local, "no-catalog-model"))

    bad = %{"opencode-go/no-catalog-model" => [context_window: 0]}
    Application.put_env(:helyx_plugins, :models, bad)

    assert Gateway.stream("no-catalog-model", %Context{}, session_id: "s") ==
             {:error, {:bad_config, [:models, "opencode-go/no-catalog-model", :context_window]}}
  end

  # The seam is for tests only; it comes after
  # provider and engine options, so later options can replace key and user agent too.
  test ":openai_req_options rejects non-keywords and lets later options win" do
    for value <- [:plug, %{plug: nil}, [1], [{"plug", nil}], [{:plug, nil} | :tail]] do
      Application.put_env(:helyx_plugins, :openai_req_options, value)

      assert Gateway.stream("kimi-k2", %Context{}, session_id: "s") ==
               {:error, {:bad_config, [:openai_req_options]}},
             inspect(value)
    end

    test = self()
    fail = &Conn.send_resp(&1, 400, "first plug")

    pass = fn conn ->
      send(test, {:seen, req_headers(conn, ~w(x-a authorization user-agent))})
      reply(conn, [delta(%{content: "Hi"}, "stop"), "[DONE]"])
    end

    opts = [plug: fail, headers: [{"x-a", "1"}], auth: {:bearer, "other"}, user_agent: "other"]
    Application.put_env(:helyx_plugins, :openai_req_options, opts ++ [plug: pass])

    assert {:text_delta, "Hi"} in stream_events(Gateway, "kimi-k2")
    assert_received {:seen, [["1"], ["Bearer other"], ["other"]]}
  end

  @max_key_bytes 4_096

  test "api keys enforce presence, #{@max_key_bytes}-byte max, and bearer charset" do
    test = self()

    plug(fn conn ->
      send(test, {:auth, Conn.get_req_header(conn, "authorization")})
      reply(conn, [delta(%{content: "Hi"}, "stop"), "[DONE]"])
    end)

    key = String.duplicate("k", @max_key_bytes - 8) <> "-._~+/=="
    System.put_env("OPENCODE_API_KEY", key)
    assert {:text_delta, "Hi"} in stream_events()
    assert_received {:auth, ["Bearer " <> ^key]}

    plug(fn _conn -> flunk("no request") end)
    missing = {:error, {:missing_env, "OPENCODE_API_KEY"}}
    System.delete_env("OPENCODE_API_KEY")
    assert Gateway.stream("kimi-k2", %Context{}, session_id: "s") == missing
    System.put_env("OPENCODE_API_KEY", "")
    assert Gateway.stream("kimi-k2", %Context{}, session_id: "s") == missing

    bad =
      ["a b", "a\tb", "a\rb", "a\nb", "a" <> <<0x7F>>, "clé", ~s(a"b), "a\\b"] ++
        ["a*", "a=b", "=", "a!", String.duplicate("k", @max_key_bytes + 1)]

    for value <- bad do
      System.put_env("OPENCODE_API_KEY", value)

      assert Gateway.stream("m", %Context{}, session_id: "s") ==
               {:error, {:bad_env, "OPENCODE_API_KEY"}},
             inspect(value)
    end
  end

  @max_text_bytes 2_000

  # The text of an HTTP error names the status and the two fields of an
  # error object. The message and the raw body never reach it, so no copy
  # of the key can, not even one that overlaps another.
  test "HTTP error text keeps only safe type/code within body bounds and never leaks the key" do
    key = "test-key"
    msg = String.duplicate("a", @max_text_bytes - 100)
    enc = &JSON.encode!(%{error: &1})
    bad_types = [key, "x" <> key <> key, "UPPER", String.duplicate("a", 65), 1]
    code_only = "HTTP 400 (code: invalid_api_key)"
    auth = %{type: "authentication_error", code: "invalid_api_key", message: "bad key #{key}"}
    in_bound = %{type: "invalid_request_error", code: "context_length_exceeded", message: msg}

    cases =
      [
        {401, enc.(auth), "HTTP 401 (authentication_error: invalid_api_key)"},
        {400, enc.(in_bound), "HTTP 400 (invalid_request_error: context_length_exceeded)"},
        {400, enc.(%{type: "test", code: "key"}), "HTTP 400 (test: key)"},
        {400, enc.(%{message: key, details: List.duplicate(key, 10)}), "HTTP 400"},
        {400, String.duplicate("a", @max_text_bytes + 1), "HTTP 400"},
        {400, String.duplicate("a", @max_text_bytes - 2) <> "😀😀", "HTTP 400"}
      ] ++ for(t <- bad_types, do: {400, enc.(%{type: t, code: "invalid_api_key"}), code_only})

    for {status, body, text} <- cases do
      assert http_events(status, body) == [http_error(status, text)], text
    end

    no_obj =
      ["bad key test-key", "", ~s({"message":"bad key test-key"})] ++
        [~s({"error":"test-key"}), ~s({"error":{"message":"bad test-key"}})]

    for body <- no_obj do
      assert http_events(401, body) == [http_error(401, "HTTP 401")], body
      # With no key too, the body is not text.
      assert http_events(401, body, Local) == [http_error(401, "HTTP 401", "local")], body
    end

    # A message is never read, so neither its `\/` form nor its decoded form reaches the text.
    System.put_env("OPENCODE_API_KEY", "sk-ab/cd")

    assert http_events(401, ~S({"error":{"message":"bad sk-ab\/cd or sk-ab/cd"}})) ==
             [http_error(401, "HTTP 401")]
  end

  test "Helyx.Reason.text and SSE api_error/bad_chunk format safe fields and omit keys" do
    rate_limit = %{type: "rate_limit_error", code: "rate_limit_exceeded", message: "bad test-key"}

    expected_err = %ProviderError{
      provider: "opencode-go",
      kind: :api_error,
      text: "API error (rate_limit_error: rate_limit_exceeded)"
    }

    assert sse_events([%{error: rate_limit}]) == [{:error, expected_err}]

    for body <- ["bad key", ""] do
      assert [{:error, reason}] = http_events(401, body)
      assert Helyx.Reason.text(reason) == "opencode-go: HTTP 401", inspect(body)
    end

    generic =
      [%{code: 1}, %{message: ""}, %{message: 1}, "rate limited"] ++
        [
          %{message: "bad test-key " <> String.duplicate("a", 2_000)},
          %{type: "test-key", code: "test-key", message: "bad test-key", "test-key": ["test-key"]}
        ]

    for error <- generic do
      assert [{:error, %ProviderError{kind: :api_error} = reason}] = sse_events([%{error: error}])
      assert Helyx.Reason.text(reason) == "opencode-go: API error", inspect(error)
    end

    overloaded = %{type: "overloaded_error", details: List.duplicate(0, 10_001)}
    assert [{:error, reason}] = sse_events([%{error: overloaded}])
    assert Helyx.Reason.text(reason) == "opencode-go: API error (overloaded_error)"
    assert sse_events(["not json test-key"]) == [{:error, {:bad_chunk, ""}}]
  end

  test "a key in streamed deltas, non-string deltas, and tool call structs is masked" do
    # Core rejects a delta that is not a string, and its error holds the event.
    chunks = [delta(%{content: %{x: "test-key"}}), delta(%{content: "say test-key"}, "stop")]

    assert [{:text_delta, %{"x" => "********"}}, {:text_delta, "say ********"}, {:done, _}] =
             sse_events(chunks ++ ["[DONE]"])

    # A tool call event is a struct: the mask walks its fields.
    args = ~s({"command": "echo test-key"})
    call_delta = tc_delta(0, id: "call_test-key", type: "function", name: "bash", arguments: args)

    assert [{:tool_call, call}, {:done, _}] =
             sse_events([call_delta, delta(%{}, "tool_calls"), "[DONE]"])

    assert call == %ToolCall{
             id: "call_********",
             name: "bash",
             arguments: %{"command" => "echo ********"}
           }
  end

  test "prompt caching preserves stable prefixes across ephemeral changes, stamps cache_control/prompt_cache_key, sorts JSON keys, and parses cache_write_tokens" do
    System.put_env("OPENAI_API_KEY", "sk-openai-test")
    System.put_env("OPENROUTER_API_KEY", "sk-openrouter-test")

    on_exit(fn ->
      System.delete_env("OPENAI_API_KEY")
      System.delete_env("OPENROUTER_API_KEY")
    end)

    test = self()

    plug(fn conn ->
      {:ok, raw, conn} = Conn.read_body(conn)
      send(test, {:raw_request, raw, JSON.decode!(raw)})
      reply(conn, [delta(%{content: "ok"}, "stop"), "[DONE]"])
    end)

    tool_a = %{
      name: "alpha",
      description: "First tool.",
      parameters: %{
        "type" => "object",
        "properties" => %{"z" => %{"type" => "string"}, "a" => %{"type" => "integer"}}
      }
    }

    tool_b = %{name: "beta", description: "Second tool.", parameters: %{"type" => "object"}}
    u1 = Message.user("first question")
    tc = %ToolCall{id: "c1", name: "alpha", arguments: Map.new(1..40, &{"k#{&1}", &1})}
    a1 = %Message{role: :assistant, content: [tc]}
    t1 = Message.tool_result(tc, {:ok, "tool output"})

    # 1. OpenAI auto mode: identical history with changing ephemeral produces byte-identical prefix before the reminder.
    long_sid = String.duplicate("s", 80)

    ctx1 = %Context{
      system: ["Workspace rules", "Session s1"],
      messages: [u1, a1, t1],
      ephemeral: ["Clock: 10:00"],
      tools: [tool_a, tool_b]
    }

    ctx1_next_tick = %{ctx1 | ephemeral: ["Clock: 10:01"]}

    assert {:ok, s1} =
             OpenAI.stream("gpt-5", ctx1,
               provider_id: "openai",
               session_id: long_sid,
               turn_id: "t1"
             )

    assert Enum.to_list(s1) != []
    assert_received {:raw_request, raw1, body1}

    assert {:ok, s1_tick} =
             OpenAI.stream("gpt-5", ctx1_next_tick,
               provider_id: "openai",
               session_id: long_sid,
               turn_id: "t2"
             )

    assert Enum.to_list(s1_tick) != []
    assert_received {:raw_request, raw1_tick, body1_tick}

    assert body1["prompt_cache_key"] == String.duplicate("s", 64)
    assert body1["tools"] == body1_tick["tools"]
    assert Enum.drop(body1["messages"], -1) == Enum.drop(body1_tick["messages"], -1)
    [raw_prefix_1, _] = String.split(raw1, "<system-reminder>", parts: 2)
    [raw_prefix_2, _] = String.split(raw1_tick, "<system-reminder>", parts: 2)
    assert raw_prefix_1 == raw_prefix_2

    assert List.last(body1["messages"]) == %{
             "role" => "user",
             "content" => "<system-reminder>\nClock: 10:00\n</system-reminder>"
           }

    assert List.last(body1_tick["messages"]) == %{
             "role" => "user",
             "content" => "<system-reminder>\nClock: 10:01\n</system-reminder>"
           }

    # Canonical JSON sorts keys deterministically (including nested tool parameters and 40-key tool_call arguments).
    assert raw1 =~ ~s("properties":{"a":{"type":"integer"},"z":{"type":"string"}})

    assert Enum.at(body1["messages"], 2)["tool_calls"]
           |> hd()
           |> get_in(["function", "arguments"])
           |> String.starts_with?(~s({"k1":1,"k10":10,))

    # 2. OpenRouter Anthropic auto mode: identical history + changing ephemeral keeps raw prefix byte-identical,
    #    and stamps <= 4 cache_control breakpoints (last tool, system[0], system[last], last stable msg before ephemeral).
    ctx_or = %Context{
      system: ["Workspace rules", "Middle block", "Session s1"],
      messages: [u1, a1, t1],
      ephemeral: ["Mode: safe (1)"],
      tools: [tool_a, tool_b]
    }

    assert {:ok, s_or} =
             OpenAI.stream("anthropic/claude-sonnet-4", ctx_or,
               provider_id: "openrouter",
               session_id: "sess-or",
               turn_id: "t1"
             )

    assert Enum.to_list(s_or) != []
    assert_received {:raw_request, raw_or_1, body_or}

    assert {:ok, s_or_2} =
             OpenAI.stream("anthropic/claude-sonnet-4", %{ctx_or | ephemeral: ["Mode: safe (2)"]},
               provider_id: "openrouter",
               session_id: "sess-or",
               turn_id: "t2"
             )

    assert Enum.to_list(s_or_2) != []
    assert_received {:raw_request, raw_or_2, _body_or_2}
    [or_prefix_1, _] = String.split(raw_or_1, "<system-reminder>", parts: 2)
    [or_prefix_2, _] = String.split(raw_or_2, "<system-reminder>", parts: 2)
    assert or_prefix_1 == or_prefix_2

    refute Map.has_key?(body_or, "prompt_cache_key")
    [wire_a, wire_b] = body_or["tools"]
    refute Map.has_key?(wire_a, "cache_control")
    assert wire_b["cache_control"] == %{"type" => "ephemeral"}

    [sys_msg, _, _, tool_msg, eph_msg] = body_or["messages"]

    assert sys_msg["content"] == [
             %{
               "type" => "text",
               "text" => "Workspace rules",
               "cache_control" => %{"type" => "ephemeral"}
             },
             %{"type" => "text", "text" => "Middle block"},
             %{
               "type" => "text",
               "text" => "Session s1",
               "cache_control" => %{"type" => "ephemeral"}
             }
           ]

    # Last stable message is role: "tool" — cache_control lives inside its content array, NEVER at top level.
    refute Map.has_key?(tool_msg, "cache_control")

    assert tool_msg["content"] == [
             %{
               "type" => "text",
               "text" => "tool output",
               "cache_control" => %{"type" => "ephemeral"}
             }
           ]

    # Trailing ephemeral reminder is never marked as a cache breakpoint.
    assert eph_msg == %{
             "role" => "user",
             "content" => "<system-reminder>\nMode: safe (1)\n</system-reminder>"
           }

    # Explicit prompt_cache: :none opt disables breakpoints and prompt_cache_key (e.g. one-shot UtilityModel calls).
    assert {:ok, s_or_none} =
             OpenAI.stream("anthropic/claude-sonnet-4", ctx_or,
               provider_id: "openrouter",
               session_id: "sess-or",
               turn_id: "t3",
               prompt_cache: :none
             )

    assert Enum.to_list(s_or_none) != []
    assert_received {:raw_request, _, body_or_none}
    assert is_binary(hd(body_or_none["messages"])["content"])
    refute Enum.any?(body_or_none["tools"], &Map.has_key?(&1, "cache_control"))

    # 3. Non-Anthropic OpenRouter models and custom local endpoints do not receive cache_control.
    assert {:ok, s_or_oai} =
             OpenAI.stream("openai/gpt-5", ctx1,
               provider_id: "openrouter",
               session_id: "sess-oai",
               turn_id: "t1"
             )

    assert Enum.to_list(s_or_oai) != []
    assert_received {:raw_request, _, body_or_oai}
    assert body_or_oai["prompt_cache_key"] == "sess-oai"
    assert is_binary(hd(body_or_oai["messages"])["content"])

    assert {:ok, s_local} = Local.stream("llama", ctx1, session_id: "sess-loc", turn_id: "t1")
    assert Enum.to_list(s_local) != []
    assert_received {:raw_request, _, body_local}
    refute Map.has_key?(body_local, "prompt_cache_key")
    assert is_binary(hd(body_local["messages"])["content"])

    # 4. OpenAI.Events parses prompt_tokens_details.cache_write_tokens inclusively and rejects overflow.
    assert [{:done, %{usage: usage}}] =
             sse_events([
               delta(%{}, "stop"),
               %{
                 choices: [],
                 usage: %{
                   prompt_tokens: 1_000,
                   completion_tokens: 50,
                   prompt_tokens_details: %{cached_tokens: 600, cache_write_tokens: 200}
                 }
               },
               "[DONE]"
             ])

    assert usage == %Usage{
             input: 200,
             output: 50,
             cache_read: 600,
             cache_write: 200,
             context_tokens: 1_050
           }

    assert [{:error, {:bad_chunk, ""}}] =
             sse_events([
               delta(%{}, "stop"),
               %{
                 choices: [],
                 usage: %{
                   prompt_tokens: 500,
                   completion_tokens: 10,
                   prompt_tokens_details: %{cached_tokens: 300, cache_write_tokens: 300}
                 }
               },
               "[DONE]"
             ])

    # 5. HarnessIO.split_prompt prepends ephemeral reminders before the trailing user prompt
    #    so harness CLIs (like Claude Code) still recognize slash commands in the last text block.
    {prompt, history} =
      Helyx.HarnessIO.split_prompt([u1, a1, Message.user("/context")], ["Mode: safe"])

    assert Enum.map(history, & &1.role) == [:user, :assistant]

    assert Enum.map(prompt, &Message.text/1) == [
             "<system-reminder>\nMode: safe\n</system-reminder>",
             "/context"
           ]

    # 6. Endpoint rejects invalid :prompt_cache modes.
    assert_raise ArgumentError, fn ->
      Endpoint.new!(id: "x", base_url: "https://example.com/v1", prompt_cache: :invalid)
    end
  end
end
