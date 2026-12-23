defmodule Helyx.Test.SingleA do
  @moduledoc false
  @behaviour Helyx.Compaction
  def name, do: "single-a"
  def compact(context, _opts), do: context
end

defmodule Helyx.Test.SingleB do
  @moduledoc false
  @behaviour Helyx.Compaction
  def name, do: "single-b"
  def compact(context, _opts), do: context
end

defmodule Helyx.Test.MultiA do
  @moduledoc false
  @behaviour Helyx.ModelContext
  def name, do: "multi-a"
  def build(context, _opts), do: context
end

defmodule Helyx.Test.MultiB do
  @moduledoc false
  @behaviour Helyx.ModelContext
  def name, do: "multi-b"
  def build(context, _opts), do: context
end

defmodule Helyx.Test.MultiChild do
  @moduledoc false
  # A plugin with a process, which Core starts under its own supervisor.
  @behaviour Helyx.ModelContext
  def name, do: "multi-child"
  def build(context, _opts), do: context
  def child_spec(opts), do: %{id: __MODULE__, start: {Agent, :start_link, [fn -> opts end]}}
end

defmodule Helyx.Test.ModelContext do
  @moduledoc false
  # Marks the context so a provider can show it was built.
  @behaviour Helyx.ModelContext

  @impl true
  def build(context, opts), do: %{context | system: "built for #{opts[:cwd]}"}
end

defmodule Helyx.Test.UserText do
  @moduledoc false
  # The optional `user_text/2` of `Helyx.ModelContext` for the session
  # tests: "expand me" gives "expanded", "too large" gives one byte over the
  # text bound, "cwd" gives the cwd that the plugin got, and every other
  # text comes back as it is.
  @behaviour Helyx.ModelContext

  @impl true
  def build(context, _opts), do: context

  @impl true
  def user_text("expand me", _opts), do: "expanded"
  def user_text("too large", _opts), do: String.duplicate("x", 4 * 1_048_576 + 1)
  def user_text("cwd", opts), do: "cwd:" <> Keyword.fetch!(opts, :cwd)
  def user_text(text, _opts), do: text
end

defmodule Helyx.Test.Compaction do
  @moduledoc false
  # Appends to the system prompt so tests see it ran after model context.
  @behaviour Helyx.Compaction

  @impl true
  def compact(context, _opts), do: %{context | system: "#{context.system}, compacted"}
end

defmodule Helyx.Test.NoInterface do
  @moduledoc false
  def name, do: "none"
end

defmodule Helyx.Test.ProviderOther do
  @moduledoc false
  # A second provider with its own id, so a test can switch between two
  # provider modules. Every model answers "from other".
  use Helyx.Provider.Loop

  @impl true
  def id, do: "other"

  @impl true
  def stream(_model, _context, _opts) do
    {:ok, [{:text_delta, "from other"}, {:done, %{stop_reason: :end_turn, usage: nil}}]}
  end
end

defmodule Helyx.Test.BadLimit do
  @moduledoc false
  # A provider whose `max_output_tokens?/0` breaks its contract: a return
  # that is not a boolean.
  use Helyx.Provider.Loop

  @impl true
  def id, do: "badlimit"

  # The bad result is the point of this provider.
  @dialyzer {:nowarn_function, max_output_tokens?: 0}
  @impl Helyx.Provider
  def max_output_tokens?, do: :yes

  @impl true
  def stream(_model, _context, _opts),
    do: {:ok, [{:text_delta, "bad"}, {:done, %{stop_reason: :end_turn, usage: nil}}]}
end

defmodule Helyx.Test.BadId do
  @moduledoc false
  # A provider whose `id/0` is "bad_id" until the calling process puts a
  # mode under `:bad_id`. Then it raises or returns the value, so the value
  # "test" makes it a twin of Helyx.Test.Provider.
  use Helyx.Provider.Loop

  # The bad results are the point of this provider.
  @dialyzer {:nowarn_function, id: 0}
  @impl true
  def id do
    case Process.get(:bad_id) do
      nil -> "bad_id"
      :raise -> raise "no id"
      other -> other
    end
  end

  @impl true
  def stream(_model, _context, _opts), do: {:ok, []}
end

defmodule Helyx.Test.Provider do
  @moduledoc false
  # Model-dispatched test provider (`"test/<model>"`) for session/loop tests.
  # Fixed event lists live in `@fixed`; dynamic/tool-calling/error streams are
  # defined in `stream/3` below.
  use Helyx.Provider.Loop

  alias Helyx.Message.ToolCall

  @done {:done, %{stop_reason: :end_turn, usage: nil}}
  @tool_use {:done, %{stop_reason: :tool_use, usage: nil}}

  # The models whose stream is a fixed list of events.
  @fixed %{
    "ok" => [{:text_delta, "ok"}, @done],
    "priced" => [
      {:text_delta, "ok"},
      {:done,
       %{stop_reason: :end_turn, usage: %Helyx.Usage{input: 1, cost: 0.5, cost_kind: :list}}}
    ],
    "empty" => [],
    "garbage" => [{:text_delta, 42}],
    "long_error" => [{:error, "a" <> String.duplicate("é", 3000)}],
    "exception_error" => [{:error, %RuntimeError{message: "rate limited"}}],
    "wide_error" => [{:error, Enum.to_list(1..100)}],
    "raw_bytes" => [{:text_delta, <<"hi", 255>>}],
    "wide" => [{:text_delta, "hello", :extra}],
    "raw_call" => [{:tool_call, %ToolCall{id: "c", name: <<"bash", 255>>, arguments: %{}}}, @done],
    "bad_call" => [{:tool_call, %ToolCall{id: "c", name: %{}, arguments: %{}}}],
    "empty_id" => [{:tool_call, %ToolCall{id: "", name: "bash", arguments: %{}}}, @done],
    "raw_args" => [{:tool_call, %ToolCall{id: "c", name: "bash", arguments: ~s({"text": )}}],
    "bad_args" => [
      {:tool_call, %ToolCall{id: "c", name: "bash", arguments: %{"text" => {1, 2}}}},
      @done
    ],
    "bad_stop" => [{:text_delta, "hi"}, {:done, %{stop_reason: :banana, usage: nil}}],
    "aborted_stop" => [{:text_delta, "hi"}, {:done, %{stop_reason: :aborted, usage: nil}}],
    "error_stop" => [{:text_delta, "hi"}, {:done, %{stop_reason: :error, usage: nil}}],
    "harness_event" => [{:text_delta, "hi"}, {:message_end, :end_turn, nil}, @done],
    "repeat_id" => [
      {:tool_call, %ToolCall{id: "c", name: "upcase", arguments: %{"text" => "a"}}},
      {:tool_call, %ToolCall{id: "c", name: "upcase", arguments: "secret"}},
      @tool_use
    ]
  }

  @impl true
  def id, do: "test"

  @impl Helyx.Provider
  def max_output_tokens?, do: true

  @impl true
  def stream(model, _context, _opts) when is_map_key(@fixed, model),
    do: {:ok, Map.fetch!(@fixed, model)}

  # A call with no block that reports one input token, or a usage map
  # that is not a `Helyx.Usage`.
  def stream("limit", _context, opts),
    do: {:ok, [{:text_delta, inspect(opts[:max_output_tokens])}, @done]}

  def stream("usage_only", _context, _opts),
    do: {:ok, [{:done, %{stop_reason: :end_turn, usage: %Helyx.Usage{input: 1, output: 2}}}]}

  def stream("bad_usage_only", _context, _opts),
    do: {:ok, [{:done, %{stop_reason: :end_turn, usage: %{input: 1}}}]}

  # A message closed at a tool call with a full usage, then a message with
  # the unknown usage.
  def stream("usage", %Helyx.Context{messages: messages}, _opts) do
    full = %Helyx.Usage{
      input: 3,
      output: 4,
      cache_read: 5,
      cache_write: 6,
      cost: 0.5,
      cost_kind: :list,
      context_tokens: 18,
      context_window: 1000
    }

    if last_result?(messages),
      do:
        {:ok, [{:text_delta, "done"}, {:done, %{stop_reason: :end_turn, usage: %Helyx.Usage{}}}]},
      else:
        {:ok,
         [call("1", "upcase", %{"text" => "a"}), {:done, %{stop_reason: :tool_use, usage: full}}]}
  end

  def stream("blocks", %Helyx.Context{messages: messages}, _opts) do
    if last_result?(messages),
      do: {:ok, [{:text_delta, "done"}, @done]},
      else: {:ok, blocks()}
  end

  def stream("loop", %Helyx.Context{messages: messages}, _opts),
    do:
      echo_after(messages, [
        call("c1", "upcase", %{"text" => "hi"}),
        call("c2", "nope", %{}),
        @tool_use
      ])

  def stream("serial", %Helyx.Context{messages: messages}, _opts),
    do: echo_after(messages, slow_calls([{"1", 60}, {"2", 30}, {"3", 0}]))

  # Spawn gate_ask before slow_release so hands never block in release/3 before starting gate_ask.
  def stream("release_ask." <> gate, %Helyx.Context{messages: messages}, _opts),
    do:
      echo_after(messages, [
        call("a1", "gate_ask", %{"gate" => gate}),
        call("c1", "slow_release", %{"gate" => gate}),
        @tool_use
      ])

  def stream("reuse." <> gate, %Helyx.Context{messages: messages}, _opts) do
    case Enum.count(messages, &(&1.role == :tool_result)) do
      0 -> {:ok, [call("1", "bg_ask", %{"gate" => gate}), @tool_use]}
      1 -> {:ok, [call("1", "gate_wait", %{"gate" => gate}), @tool_use]}
      _ -> {:ok, echo_results(messages)}
    end
  end

  def stream("call." <> name, %Helyx.Context{messages: messages}, _opts),
    do: echo_after(messages, [call("c1", name, %{}), @tool_use])

  def stream("big_args", %Helyx.Context{messages: messages}, _opts),
    do:
      echo_after(messages, [
        call("c1", "upcase", %{"text" => String.duplicate("é", 3_000)}),
        @tool_use
      ])

  def stream("ask", %Helyx.Context{messages: messages}, _opts),
    do: echo_after(messages, [call("a1", "ask", %{"request" => %{"q" => "one"}}), @tool_use])

  def stream("ask2", %Helyx.Context{messages: messages}, _opts),
    do:
      echo_after(messages, [
        call("a1", "ask", %{"request" => %{"q" => "one"}}),
        call("a2", "ask", %{"request" => %{"q" => "two"}}),
        @tool_use
      ])

  def stream("ask_bad", %Helyx.Context{messages: messages}, _opts),
    do: echo_after(messages, [call("a1", "ask", %{"request" => "not an object"}), @tool_use])

  def stream("ask_twice", %Helyx.Context{messages: messages}, _opts) do
    requests = [%{"q" => "one"}, %{"q" => "two"}]
    echo_after(messages, [call("a1", "ask", %{"requests" => requests}), @tool_use])
  end

  def stream("binary", %Helyx.Context{messages: messages}, _opts),
    do: echo_after(messages, [call("b", "binary", %{}), @done])

  # Echoes the text of the last message only.
  def stream("kill", %Helyx.Context{messages: messages}, _opts) do
    case List.last(messages) do
      %Helyx.Message{role: :tool_result} = m ->
        {:ok, [{:text_delta, Helyx.Message.text(m)}, @done]}

      _ ->
        {:ok, [call("k", "kill", %{}), @done]}
    end
  end

  def stream("cut", %Helyx.Context{messages: messages}, _opts),
    do: echo_after(messages, two_calls(:max_tokens))

  def stream("abort", %Helyx.Context{messages: messages}, _opts) do
    if any_result?(messages),
      do: {:ok, echo_results(messages)},
      else: {:ok, slow_calls(for id <- ["1", "2", "3"], do: {id, 60_000})}
  end

  def stream("stuck", %Helyx.Context{messages: messages}, _opts) do
    if any_result?(messages) do
      {:ok, echo_results(messages)}
    else
      gate = Helyx.Message.text(Enum.find(messages, &(&1.role == :user)))
      arguments = %{"handles" => [%{"gate" => gate}, "keep"], "ms" => 60_000}
      {:ok, [call("1", "hold", arguments), @tool_use]}
    end
  end

  def stream("steer", %Helyx.Context{messages: messages}, _opts),
    do: steer_after(messages, slow_calls([{"1", 200}]))

  def stream("steer." <> gate, %Helyx.Context{messages: messages}, _opts),
    do: steer_after(messages, [call("1", "gate", %{"gate" => gate}), @tool_use])

  # One background run that waits for the gate <name>; after any tool
  # result, the user message texts so far, joined with "|".
  def stream("bg." <> gate, %Helyx.Context{messages: messages}, _opts),
    do: steer_after(messages, [call("1", "background", %{"gate" => gate}), @tool_use])

  # Six calls: an integer of 400,000 digits nested in the arguments, a good
  # call whose struct has one more key with the large integer, the largest
  # permitted integer (100 digits), a good call, the large integer as a map key, and the large integer in a struct
  # that JSON encodes. After the results, one more key of the `:done` map
  # holds the large integer.
  def stream("big_int", %Helyx.Context{messages: messages}, _opts) do
    huge = huge()

    if last_result?(messages) do
      [text, {:done, done}] = echo_results(messages)

      {:ok,
       [text, {:done, Map.put(%{done | usage: %Helyx.Usage{input: 2, output: 3}}, :extra, huge)}]}
    else
      {:ok,
       [
         call("c1", "upcase", %{"text" => "one", "n" => [%{"deep" => -huge}]}),
         {:tool_call, Map.put(elem(call("c2", "upcase", %{"text" => "two"}), 1), :extra, huge)},
         call("c3", "upcase", %{"text" => "three", "n" => 10 ** 100 - 1}),
         call("c4", "upcase", %{"text" => "four"}),
         call("c5", "upcase", %{"text" => "five", huge => 1}),
         call("c6", "upcase", %{"text" => "six", "d" => %Date{year: huge, month: 1, day: 1}}),
         @tool_use
       ]}
    end
  end

  def stream("gate." <> gate, _context, _opts),
    do: {:ok, Helyx.Test.Gate.stream([:gate | Map.fetch!(@fixed, "ok")], gate)}

  def stream("burst." <> n, _context, opts),
    do: {:ok, Helyx.Test.Burst.stream(String.to_integer(n), opts)}

  def stream("tools", %Helyx.Context{tools: tools}, _opts) do
    {:ok, [{:text_delta, Enum.map_join(tools, ",", & &1.name)}, @done]}
  end

  def stream("system", %Helyx.Context{system: system}, _opts) do
    {:ok, [{:text_delta, system || "no system"}, @done]}
  end

  def stream("throw", _context, _opts), do: {:ok, Stream.map([1], fn _ -> throw(:boom) end)}
  def stream("exit", _context, _opts), do: {:ok, Stream.map([1], fn _ -> exit(:boom) end)}

  def stream("exit_normal", _context, _opts),
    do: {:ok, Stream.map([1], fn _ -> Process.exit(self(), :normal) end)}

  def stream("bad_event." <> gate, _context, _opts),
    do: {:ok, Helyx.Test.Gate.stream([:gate, {:message_end, :end_turn, nil}, :gate], gate)}

  def stream("crash", _context, _opts), do: {:ok, raise_after([{:text_delta, "so far"}], "boom")}

  def stream("fail_after." <> how, _context, _opts),
    do: {:ok, Stream.concat([{:text_delta, "so far"}], Stream.map([1], fn _ -> fail(how) end))}

  def stream("hang", _context, _opts) do
    {:ok,
     Stream.concat(
       [{:text_delta, "so far"}],
       Stream.repeatedly(fn -> Process.sleep(:infinity) end)
     )}
  end

  def stream("error_tail", _context, _opts) do
    {:ok, raise_after([{:error, :overloaded}], "pulled past the error")}
  end

  def stream("transcript", %Helyx.Context{messages: messages}, _opts) do
    text = Enum.map_join(messages, "\n", &"#{&1.role}:#{Helyx.Message.text(&1)}")
    {:ok, [{:text_delta, text}, @done]}
  end

  # First turn ends with a usage the file format cannot hold; a later "again"
  # prompt ends cleanly, so a test can prove persistence survived the first.
  def stream("recover", %Helyx.Context{messages: messages}, _opts) do
    case List.last(messages) do
      %Helyx.Message{role: :user, content: [%Helyx.Message.Text{text: "again"}]} ->
        {:ok, [{:text_delta, "recovered"}, @done]}

      _ ->
        {:ok, [{:text_delta, "hi"}, {:done, %{stop_reason: :end_turn, usage: %{"in" => {1, 2}}}}]}
    end
  end

  # Large integer in a `stream/3` error reason.
  def stream("refuse_int", _context, _opts), do: {:error, {:oops, huge()}}

  def stream("error_bytes." <> n, _context, _opts),
    do: {:ok, [{:error, String.duplicate("a", String.to_integer(n))}]}

  def stream("overrun", _context, _opts) do
    {:ok, raise_after([{:text_delta, "kept"}, @done], "pulled past done")}
  end

  # Text, one good call, and one call whose arguments are cut JSON text.
  defp two_calls(stop) do
    [
      {:text_delta, "Trying"},
      call("c1", "upcase", %{"text" => "one"}),
      call("c2", "upcase", %{"text" => "two"}),
      {:done, %{stop_reason: stop, usage: nil}}
    ]
  end

  defp blocks do
    [
      {:thinking_delta, "hm"},
      {:thinking_delta, "m"},
      {:text_delta, "Listing"},
      {:text_delta, "."},
      call("call_1", "bash", %{"command" => "ls"}),
      @done
    ]
  end

  # `calls` until the last message is a tool result, then the echo of the
  # results; so a second prompt calls the tools again.
  defp echo_after(messages, calls) do
    if last_result?(messages), do: {:ok, echo_results(messages)}, else: {:ok, calls}
  end

  defp last_result?(messages), do: match?(%Helyx.Message{role: :tool_result}, List.last(messages))

  defp any_result?(messages), do: Enum.any?(messages, &(&1.role == :tool_result))

  # `calls` before any tool result; after one, the user message texts so
  # far, joined with "|", then done.
  defp steer_after(messages, calls) do
    if any_result?(messages) do
      users = for %{role: :user} = m <- messages, do: Helyx.Message.text(m)
      {:ok, [{:text_delta, Enum.join(users, "|")}, @done]}
    else
      {:ok, calls}
    end
  end

  # The tool result texts so far, joined with "|", then done.
  defp echo_results(messages) do
    results = for %{role: :tool_result} = m <- messages, do: Helyx.Message.text(m)
    [{:text_delta, Enum.join(results, "|")}, @done]
  end

  defp call(id, name, arguments),
    do: {:tool_call, %ToolCall{id: id, name: name, arguments: arguments}}

  defp slow_calls(pairs) do
    for({id, ms} <- pairs, do: call(id, "slow", %{"ms" => ms, "text" => id})) ++ [@done]
  end

  # A lazy tail that raises when pulled, so a consumer that reads past
  # `events` fails its test instead of passing silently.
  defp raise_after(events, message) do
    Stream.concat(events, Stream.map([1], fn _ -> raise message end))
  end

  # The crash shapes of the BEAM: a raw Erlang error, a throw, an exit
  # whose reason has the shape of a crash, bare or under a shutdown, and
  # an error event that holds a crash under the tag of an Erlang `catch`.
  @crash {:badarg, [{:m, :f, 0, [file: ~c"m.erl", line: 1]}]}
  defp fail("badarg"), do: :erlang.error(:badarg)
  defp fail("undef"), do: Function.identity(:helyx_no_such_module).f()
  defp fail("throw"), do: throw(:boom)
  defp fail("exit_crash"), do: exit(@crash)
  defp fail("exit_shutdown"), do: exit({:shutdown, @crash})
  defp fail("catch"), do: {:error, {:EXIT, @crash}}

  defp huge, do: Integer.pow(10, 30_000)
end

defmodule Helyx.Test.Tool do
  @moduledoc false
  # The callbacks every test tool shares: `name/0`, `description/0`, and
  # `parameters/0`, an object schema unless the tool gives one.
  defmacro __using__(opts) do
    parameters = Keyword.get(opts, :parameters, quote(do: %{"type" => "object"}))

    quote do
      @behaviour Helyx.Tool

      @impl true
      def name, do: unquote(opts[:name])
      @impl true
      def description, do: unquote(opts[:description])
      @impl true
      def parameters, do: unquote(parameters)
    end
  end
end

defmodule Helyx.Test.Tool.Transcript do
  @moduledoc false
  # Gives the count of the messages of `Helyx.Tool.transcript/0`.
  use Helyx.Test.Tool, name: "transcript", description: "count the transcript"

  @impl true
  def run(_args, _cwd), do: {:ok, "#{length(Helyx.Tool.transcript())} messages"}
end

defmodule Helyx.Test.Tool.Upcase do
  @moduledoc false
  use Helyx.Test.Tool,
    name: "upcase",
    description: "Upcases text.",
    parameters: %{"type" => "object", "properties" => %{"text" => %{"type" => "string"}}}

  @impl true
  def run(%{"text" => text}, _cwd), do: {:ok, String.upcase(text)}
end

defmodule Helyx.Test.Tool.Context do
  @moduledoc false
  # Gives the context of its call (`Helyx.Tool.context/0`) as one line.
  use Helyx.Test.Tool, name: "context", description: "Gives its call context."

  @impl true
  def run(_args, _cwd) do
    %{core: core, session_id: session_id, tools: tools, call_id: call_id, model: model} =
      Helyx.Tool.context()

    {:ok, "#{core} #{session_id} #{Enum.join(Enum.sort(tools), ",")} #{call_id} #{model}"}
  end
end

defmodule Helyx.Test.Tool.Ask do
  @moduledoc false
  # Asks the clients with its `request` argument (`Helyx.Tool.ask/1`) and
  # gives the answer as JSON, or the error as its name. With `requests`, it
  # asks for each in turn and gives the lines. Its calls run together, so
  # two can ask at once.
  use Helyx.Test.Tool, name: "ask", description: "Asks the clients."

  @impl true
  def concurrent?, do: true

  @impl true
  def run(%{"requests" => requests}, cwd),
    do: {:ok, Enum.map_join(requests, "\n", &elem(run(%{"request" => &1}, cwd), 1))}

  def run(%{"request" => request}, _cwd) do
    case Helyx.Tool.ask(request) do
      {:ok, answer} -> {:ok, JSON.encode!(answer)}
      {:error, reason} -> {:error, Atom.to_string(reason)}
    end
  end
end

defmodule Helyx.Test.Tool.UpcaseTwin do
  @moduledoc false
  # A second tool with the same name as Helyx.Test.Tool.Upcase.
  use Helyx.Test.Tool, name: "upcase", description: "Upcases text."

  @impl true
  def run(_args, _cwd), do: {:ok, "twin"}
end

defmodule Helyx.Test.Tool.Kill do
  @moduledoc false
  # A tool whose Task dies without returning.
  use Helyx.Test.Tool, name: "kill", description: "Kills its own Task."

  # run/2 never returns; the brutal kill is the point.
  @dialyzer {:nowarn_function, run: 2}
  @impl true
  def run(_args, _cwd), do: Process.exit(self(), :kill)
end

defmodule Helyx.Test.Tool.Odd do
  @moduledoc false
  # Fails in the way that "do" names, with a pid or a stack in the term, so
  # tests can see what reaches the result.
  use Helyx.Test.Tool, name: "odd", description: "Fails oddly."

  # The weird return is outside the contract on purpose.
  @dialyzer {:nowarn_function, run: 2}
  @impl true
  def run(%{"do" => "link_crash"}, _cwd) do
    spawn_link(fn -> raise "linked crash" end)
    Process.sleep(:infinity)
  end

  def run(%{"do" => "weird"}, _cwd), do: {:weird, self()}
  def run(%{"do" => "throw"}, _cwd), do: throw({:thrown, self()})
  def run(%{"do" => "exit"}, _cwd), do: exit({:exited, self()})
  def run(%{"do" => "huge"}, _cwd), do: throw(Integer.pow(10, 30_000))
end

defmodule Helyx.Test.Tool.Binary do
  @moduledoc false
  # Returns bytes that are not valid UTF-8, so tests can see the hands make
  # the result valid.
  use Helyx.Test.Tool, name: "binary", description: "Returns invalid bytes."

  @impl true
  def run(_args, _cwd), do: {:ok, <<"a", 255, "b">>}
end

defmodule Helyx.Test.Tool.Raise do
  @moduledoc false
  # Raises with a message of "bytes" bytes, so tests can see the hands bound
  # the crash text.
  use Helyx.Test.Tool, name: "raise", description: "Raises with a long message."

  @impl true
  def run(%{"bytes" => bytes}, _cwd), do: raise(String.duplicate("x", bytes))
end

defmodule Helyx.Test.Tool.Slow do
  @moduledoc false
  # Sleeps `ms` and returns `text`, so call order and finish order can differ.
  # With "gate" it waits for the gate (`Helyx.Test.Gate`) instead.
  use Helyx.Test.Tool, name: "slow", description: "Sleeps, then echoes."

  @impl true
  def run(%{"gate" => gate, "text" => text}, _cwd) do
    {:ok, "done"} = Helyx.Test.Gate.wait(gate)
    {:ok, text}
  end

  def run(%{"ms" => ms, "text" => text}, _cwd) do
    Process.sleep(ms)
    {:ok, text}
  end
end

defmodule Helyx.Test.Tool.Together do
  @moduledoc false
  # A concurrent tool (`docs/features/concurrent-tool-calls.md`). With
  # "gate" it holds `{:report, pid}` for the process registered as
  # "report", if given, waits for the gate (`Helyx.Test.Gate`), and echoes
  # "text". With "fail" it gives that text as an error result. Its release
  # is the one of the hold tool.
  use Helyx.Test.Tool, name: "together", description: "Runs beside other calls."

  @impl true
  def concurrent?, do: true

  @impl true
  def run(%{"fail" => text}, _cwd), do: {:error, text}

  def run(args, cwd) do
    with %{"report" => name} <- args,
         do: Helyx.Tool.hold({:report, Process.whereis(String.to_existing_atom(name))})

    Helyx.Test.Tool.Slow.run(args, cwd)
  end

  @impl true
  defdelegate release(handles, mode, deadline), to: Helyx.Test.Tool.Hold
end

defmodule Helyx.Test.Tool.Hold do
  @moduledoc false
  # Holds the handles in "handles" with the hands, lets go of those in
  # "unhold", then sleeps "ms", so tests can drive the release without an
  # OS resource. Its release acts on the
  # handles it gets:
  #
  #   {:report, pid}  records the release, see `Helyx.Test.Released`
  #   {:slow, ms}     sleeps ms before the release returns
  #   %{"gate" => g}  waits for :go from the gate `g` (`Helyx.Test.Gate`)
  #   :keep           stays held
  #   :raise, :exit   the release raises or exits
  #   :bad            the release returns a handle it was not given
  #   :improper       the release returns an improper list
  #
  # "keep" and %{"gate" => g} are the forms a transcript can hold. Every
  # other handle is released.
  use Helyx.Test.Tool, name: "hold", description: "Holds handles."

  @impl true
  def run(%{"handles" => handles} = args, _cwd) do
    Enum.each(handles, &Helyx.Tool.hold/1)
    with %{"unhold" => gone} <- args, do: Helyx.Tool.unhold(gone)
    Process.sleep(Map.get(args, "ms", 0))
    {:ok, "held"}
  end

  # The improper list of `:improper` is on purpose.
  @dialyzer {:nowarn_function, release: 3}
  @impl true
  def release(handles, mode, _deadline) do
    Helyx.Test.Released.report(handles, mode)
    Process.sleep(Enum.sum(for {:slow, ms} <- handles, do: ms))
    for %{"gate" => gate} <- handles, do: Helyx.Test.Gate.wait(gate)

    cond do
      :raise in handles -> raise "release failed"
      :exit in handles -> exit(:release_failed)
      :bad in handles -> [:not_given]
      :improper in handles -> [:improper | :tail]
      true -> Enum.filter(handles, &kept?/1)
    end
  end

  defp kept?(:keep), do: true
  defp kept?("keep"), do: true
  defp kept?(_handle), do: false
end

defmodule Helyx.Test.Tool.HoldTwo do
  @moduledoc false
  # A second tool module with the release of the hold tool, so tests can see
  # one release Task per module.
  use Helyx.Test.Tool, name: "hold_two", description: "Holds handles."

  @impl true
  defdelegate run(args, cwd), to: Helyx.Test.Tool.Hold
  @impl true
  defdelegate release(handles, mode, deadline), to: Helyx.Test.Tool.Hold
end

defmodule Helyx.Test.Tool.HoldBare do
  @moduledoc false
  # Holds a handle but has no release/3.
  use Helyx.Test.Tool, name: "hold_bare", description: "Holds a handle it cannot release."

  @impl true
  def run(_args, _cwd) do
    Helyx.Tool.hold(:handle)
    {:ok, "held"}
  end
end

defmodule Helyx.Test.Tool.Background do
  @moduledoc false
  # A background run with no OS resource: it takes a place, holds the
  # handles in "handles" (the release of the hold tool), answers
  # "started <path>", then waits for the gate in "gate" and returns its
  # "done". With "start" it answers that text; with "unplaced" it gives
  # a start answer with no place; with "unstarted" it waits for the gate
  # between its place and its start answer; with "gated_start" it waits
  # for the gate there too, then answers; with "twice" it takes its place
  # with two calls of `background/0`.
  use Helyx.Test.Tool, name: "background", description: "Runs until its gate opens."

  @impl true
  def run(%{"unplaced" => true}, _cwd), do: Helyx.Tool.started("no place")

  def run(%{"unstarted" => true} = args, _cwd) do
    {:ok, _place} = Helyx.Tool.background()
    Helyx.Test.Gate.wait(args["gate"])
  end

  def run(args, _cwd) do
    with {:ok, %{id: id, dir: dir}} <- place(args["twice"]) do
      Enum.each(Map.get(args, "handles", []), &Helyx.Tool.hold/1)
      if args["gated_start"], do: Helyx.Test.Gate.wait(args["gate"])
      :ok = Helyx.Tool.started(Map.get(args, "start", "started " <> Path.join(dir, id)))
      Helyx.Test.Gate.wait(args["gate"])
    end
  end

  defp place(true),
    do: with({:ok, _first} <- Helyx.Tool.background(), do: Helyx.Tool.background())

  defp place(_once), do: Helyx.Tool.background()

  @impl true
  defdelegate release(handles, mode, deadline), to: Helyx.Test.Tool.Hold
end

defmodule Helyx.Test.Tool.Unavailable do
  @moduledoc false
  # A tool whose check always fails, so tests can see a session start or
  # resume refuse it.
  use Helyx.Test.Tool, name: "unavailable", description: "Never available."

  @impl true
  def run(_args, _cwd), do: {:ok, ""}
  @impl true
  def check, do: {:error, "the frob is missing"}
end

defmodule Helyx.Test.Connected do
  @moduledoc false
  # Connected test provider (`"conn/<model>"`, ADR 0007). Reports callbacks to
  # `controller(core)`, holds `{:report, controller}` + a linked process at init,
  # and dispatches responses/holds/events by model name (see `@held`, `@events`,
  # `init/3`, `answer/3`, `info/2`, and `turn_events/1` below). Held requests send
  # `{:held, from}` to the controller and wait for `{:answer, from, value}` or `{:batch, actions}`.
  @behaviour Helyx.Provider

  alias Helyx.Message.ToolCall

  @hang ~w(hang flood stop tools block_interrupt error_interrupt late_interrupt) ++
          ~w(steer_take steer_reject steer_error steer_hold steer_block steer_early)

  @done {:done, %{stop_reason: :end_turn, usage: nil}}

  # The kind of request that each model holds.
  @held %{
    "late_turn" => :turn,
    "late_interrupt" => :interrupt,
    "late_close" => :close,
    "late_idle" => :idle_close,
    "steer_hold" => :steer,
    "context_hold" => :context
  }

  # The events of each "events.<name>" model with a fixed list.
  @events %{
    "id1" => [{:resume_id, "a", 0}],
    "id256" => [{:resume_id, String.duplicate("é", 128), 0}],
    "id257" => [{:resume_id, "a" <> String.duplicate("é", 128), 0}],
    "id0" => [{:resume_id, "", 0}],
    "raw_id" => [{:resume_id, <<255>>, 0}],
    "big_cut" => [{:resume_id, "a", Integer.pow(10, 100)}],
    "max_cut" => [{:resume_id, "a", Integer.pow(10, 100) - 1}],
    "neg_cut" => [{:resume_id, "a", -1}],
    "compaction" => [{:compaction, 5, nil}],
    "compaction_max" => [{:compaction, 1_000_000_000, 0}],
    "compaction_over" => [{:compaction, 1_000_000_001, 0}],
    "compaction_neg" => [{:compaction, -1, 0}],
    "orphan" => [{:tool_result, "nope", {:ok, "lost"}}],
    "raw_result_id" => [{:tool_result, <<255>>, {:ok, "lost"}}],
    "empty_between" => [
      {:text_delta, "a"},
      {:text_delta, ""},
      {:thinking_delta, ""},
      {:text_delta, "b"}
    ],
    "late_result" => [
      {:tool_call, %ToolCall{id: "t", name: "read", arguments: %{}}},
      {:message_end, :tool_use, nil},
      {:text_delta, "x"},
      {:message_end, :end_turn, nil},
      {:tool_result, "t", {:ok, "late"}}
    ],
    "dup_id" => [
      {:tool_call, %ToolCall{id: "t", name: "read", arguments: %{}}},
      {:tool_call, %ToolCall{id: "t", name: "bash", arguments: %{}}},
      {:tool_result, "t", {:ok, "one"}},
      {:tool_result, "t", {:ok, "two"}}
    ]
  }

  def controller(core), do: :"#{core}_controller"

  @impl true
  def id, do: "conn"

  @impl true
  def release(handles, mode, _deadline) do
    Helyx.Test.Released.report(handles, mode)
    for {:keep, _pid} = handle <- handles, do: handle
  end

  @impl true
  def init(model, tools, opts) do
    ctl = Process.whereis(controller(opts[:core]))

    if ctl do
      send(ctl, {:conn, :init, self(), {model, tools, opts}})
      Helyx.Tool.hold({:report, ctl})
      send(ctl, {:linked, self(), spawn_link(fn -> Process.sleep(:infinity) end)})
    end

    case model do
      "block_init" ->
        Process.sleep(:infinity)

      "exit_init" ->
        exit(:normal)

      model when model in ["fail_init", "keep_init"] ->
        fail_init(model, ctl)

      "crash_init" ->
        {:error, caught_crash()}

      "lost_label" ->
        receive do
          :started -> {:ok, %{model: "label", ctl: ctl, label: nil, closed: false}}
        end

      _ ->
        {:ok, %{model: model, ctl: ctl, label: opts[:resume_id], closed: false}}
    end
  end

  # "keep_init" also holds a handle that its release keeps.
  defp fail_init("keep_init", ctl) do
    Helyx.Tool.hold({:keep, ctl})
    {:error, :no_program}
  end

  defp fail_init(_model, _ctl), do: {:error, :no_program}

  @impl true
  def request({:turn, id, _} = request, from, %{model: "label", label: nil} = state) do
    label = "h#{System.unique_integer([:positive])}"
    {:ok, [reply | events], state} = request(request, from, %{state | label: label})
    {:ok, [reply, {:event, id, {:resume_id, label, 0}} | events], state}
  end

  def request(request, from, %{model: model, ctl: ctl} = state) do
    if ctl, do: send(ctl, {:conn, kind(request), self(), request})

    kind = kind(request)
    held? = @held[model] == kind and not (model == "late_close" and state.closed)
    if ctl && (held? or {model, kind} == {"steer_early", :steer}), do: send(ctl, {:held, from})
    state = %{state | closed: state.closed or request == :close}
    {:ok, if(held?, do: [], else: answer(model, request, from)), state}
  end

  @impl true

  def info({:finish, turn_id}, state), do: {:ok, [{:event, turn_id, @done}], state}

  def info({:fail, turn_id}, state),
    do: {:ok, [{:event, turn_id, {:error, :failed}}], state}

  def info({:flood, turn_id}, state) do
    deltas = for _ <- 1..10_002, do: {:event, turn_id, {:text_delta, "x"}}
    {:ok, deltas ++ [{:event, turn_id, @done}], state}
  end

  def info(:stop, state), do: {:stop, :gone, state}
  def info({:stop, actions}, state), do: {:stop, :gone, actions, state}
  def info(:bad_return, _state), do: :nope
  def info(:exit_normal, _state), do: exit(:normal)
  # The crash shapes of the BEAM in a callback, with no normalization.
  def info({:crash, :badarg}, _state), do: :erlang.error(:badarg)
  def info({:crash, :throw}, _state), do: throw(:boom)
  def info({:crash, :exit}, _state), do: exit({:badarg, [{:m, :f, 0, []}]})

  def info({:crash, :stop}, state), do: {:stop, caught_crash(), state}

  def info({:crash, :call}, _state) do
    {:ok, agent} = Agent.start(fn -> nil end)
    Agent.get(agent, fn _ -> :erlang.error(:badarg) end)
  end

  def info({:need_context, turn_id, text}, state) do
    message_end = {:message_end, :end_turn, nil}

    {:ok,
     [
       {:event, turn_id, {:text_delta, text}},
       {:event, turn_id, message_end},
       {:need_context, turn_id}
     ], state}
  end

  def info({:tool_request, turn_id, id, name, args}, state),
    do: {:ok, [{:event, turn_id, {:tool_request, id, name, args}}], state}

  def info({:ping, pid}, state) do
    send(pid, :pong)
    {:ok, [], state}
  end

  def info({:answer, from, value}, state), do: {:ok, [{:reply, from, value}], state}

  # Several actions from one callback, as one input batch of a program.
  def info({:batch, actions}, state), do: {:ok, actions, state}

  # A crash that the plugin catches and gives back as a reason, stack included.
  defp caught_crash do
    :erlang.error(:badarg)
  catch
    :error, reason -> {reason, __STACKTRACE__}
  end

  defp kind({kind, _, _, _}), do: kind
  defp kind({kind, _, _}), do: kind
  defp kind({kind, _}), do: kind
  defp kind(:close), do: :close
  defp kind(:idle_close), do: :idle_close

  # The blocks and the raise are the point of this provider.
  @dialyzer {:nowarn_function, answer: 3}
  defp answer("block_turn", {:turn, _, _}, _from), do: Process.sleep(:infinity)
  defp answer("error_turn", {:turn, _, _}, from), do: [{:reply, from, {:error, :refused}}]

  defp answer("text_error_turn", {:turn, _, _}, from),
    do: [{:reply, from, {:error, %RuntimeError{message: "fake: busy"}}}]

  defp answer("crash_turn", {:turn, _, _}, _from), do: raise("turn crashed")
  defp answer("exit_turn", {:turn, _, _}, _from), do: exit(:normal)
  defp answer("context", {:turn, _, _}, from), do: [{:reply, from, :ok}]

  defp answer("context", {:context, id, {:ok, _context}}, from),
    do: [{:reply, from, :ok}, {:event, id, @done}]

  defp answer("context", {:context, id, {:error, reason}}, from),
    do: [{:reply, from, :ok}, {:event, id, {:error, reason}}]

  defp answer("context_hold", request, from), do: answer("context", request, from)

  defp answer("events." <> name, {:turn, id, _}, from),
    do: [{:reply, from, :ok} | Enum.map(turn_events(name), &{:event, id, &1})]

  defp answer("bad_action", {:turn, _, _}, _from), do: [:bogus]
  defp answer("bad_reply", {:turn, _, _}, from), do: [{:reply, from, :maybe}]

  defp answer("bad_event", {:turn, id, _}, from),
    do: [{:reply, from, :ok}, {:event, id, {:text_delta, 42}}]

  defp answer("block_interrupt", {:interrupt, _}, _from), do: Process.sleep(:infinity)

  defp answer("error_interrupt", {:interrupt, _}, from),
    do: [{:reply, from, {:error, :still_queued}}]

  defp answer("block_close", :close, _from), do: Process.sleep(:infinity)
  defp answer("busy", :idle_close, from), do: [{:reply, from, :busy}]

  defp answer("busy_turn", :idle_close, from) do
    call = {:tool_request, "c1", "upcase", %{"text" => "hi"}}

    [
      {:event, "p1", :turn_start},
      {:event, "p1", call},
      {:need_context, "p1"},
      {:reply, from, :busy}
    ]
  end

  defp answer("block_idle", :idle_close, _from), do: Process.sleep(:infinity)

  defp answer("steer_take", {:steer, id, steer_id, _text}, from),
    do: [{:reply, from, :ok}, {:event, id, {:user_message, steer_id}}]

  defp answer("steer_reject", {:steer, _, _, _}, from), do: [{:reply, from, :rejected}]
  defp answer("steer_error", {:steer, _, _, _}, from), do: [{:reply, from, {:error, :lost}}]
  defp answer("steer_block", {:steer, _, _, _}, _from), do: Process.sleep(:infinity)

  defp answer("steer_early", {:steer, id, steer_id, _text}, _from),
    do: [{:event, id, {:user_message, steer_id}}]

  defp answer(model, {:turn, id, _}, from) when model in @hang,
    do: [{:reply, from, :ok}, {:event, id, {:text_delta, "so far"}}]

  defp answer(_model, {:turn, id, context}, from) do
    text = "echo:#{context.system}|#{Helyx.Message.text(List.last(context.messages))}"
    [{:reply, from, :ok}, {:event, id, {:text_delta, text}}, {:event, id, @done}]
  end

  defp answer(_model, _request, from), do: [{:reply, from, :ok}]

  defp turn_events("open_call"),
    do: @events |> Map.fetch!("dup_id") |> Enum.drop(-1) |> Enum.concat([@done])

  defp turn_events("result_" <> kind) do
    call = %ToolCall{id: "c1", name: "bash", arguments: %{}}

    [
      {:tool_call, call},
      {:tool_result, "c1", {:ok, result_text(kind)}},
      {:text_delta, "ok"},
      @done
    ]
  end

  # The bound of the open message is 8 MiB (`Helyx.Session.Turn`).
  defp turn_events("message_at_bound"),
    do: bound_message() ++ [{:message_end, :end_turn, nil}] ++ bound_message() ++ [@done]

  # One byte under the bound, then a 2-byte character across it.
  defp turn_events("message_over_bound") do
    List.update_at(bound_message(), -1, fn {:text_delta, "x" <> t} -> {:text_delta, t} end) ++
      [{:thinking_delta, "é"}, {:text_delta, "ok"}, @done]
  end

  # The call counts as its JSON `["c1","bash",{}]`, 16 bytes.
  defp turn_events("call_at_bound") do
    cut = fn {:text_delta, t} -> {:text_delta, binary_part(t, 16, byte_size(t) - 16)} end

    List.update_at(bound_message(), -1, cut) ++
      [
        {:tool_call, bound_call()},
        {:tool_result, "c1", {:ok, "done"}},
        {:text_delta, "ok"},
        @done
      ]
  end

  defp turn_events("empty_only"), do: [{:text_delta, ""}, {:thinking_delta, ""}, @done]

  # The block bound is 1,024 (`Helyx.Session.Turn`).
  defp turn_events("blocks_over_bound") do
    Enum.map(1..1_025, &if(rem(&1, 2) == 0, do: {:thinking_delta, "b"}, else: {:text_delta, "a"})) ++
      [@done]
  end

  defp turn_events("first_over_bound"),
    do: [{:text_delta, String.duplicate("x", 8 * 1_048_576 + 1)}, @done]

  defp turn_events("call_over_bound"), do: bound_message() ++ [{:tool_call, bound_call()}, @done]

  defp turn_events(name), do: Map.fetch!(@events, name) ++ [{:text_delta, "ok"}, @done]

  # 8 MiB in deltas of 1 MiB, thinking then text.
  defp bound_message do
    mib = String.duplicate("x", 1_048_576)
    List.duplicate({:thinking_delta, mib}, 4) ++ List.duplicate({:text_delta, mib}, 4)
  end

  defp bound_call, do: %ToolCall{id: "c1", name: "bash", arguments: %{}}

  defp result_text("multibyte"), do: String.duplicate("x", 65_535) <> "é"
  defp result_text("raw"), do: :binary.copy(<<255>>, 60_000)
  defp result_text(bytes), do: String.duplicate("x", String.to_integer(bytes))
end

defmodule Helyx.Test.PrepareContext do
  @moduledoc false
  # Sets the system prompt to "prepared", unless the last user message is
  # "block_prepare" (the build sends `{:preparing, pid}` to the controller
  # of `Helyx.Test.Connected`, if one is registered, and blocks),
  # "hold_prepare" (it waits for `:continue`, then sets "prepared"),
  # "raise_prepare" (it raises), "nil_build" (it returns nil), "bad_build"
  # (it returns a map), "forged_build" (a struct without :system),
  # "bad_system" (a system prompt that is not a string), "raw_system" (a
  # system prompt that is not valid UTF-8),
  # "bad_messages_build" (the messages are not a list), "improper_build"
  # (the messages are an improper list), or "improper_tools_build" (the
  # tools are an improper list). A last message "fresh" sets it to
  # "prepared for <turn_id>".
  @behaviour Helyx.ModelContext

  @impl true
  def build(context, opts) do
    case context.messages |> List.last() |> Helyx.Message.text() do
      "fresh" -> %{context | system: "prepared for #{opts[:turn_id]}"}
      "raw_system" -> %{context | system: <<255>>}
      "hold_prepare" -> receive(do: (:continue -> %{context | system: "prepared"}))
      "block_prepare" -> block(opts)
      text -> build_text(text, context)
    end
  end

  defp build_text(text, context) do
    case text do
      "raise_prepare" -> raise "prepare failed"
      "nil_build" -> nil
      "bad_build" -> Map.from_struct(context)
      "forged_build" -> Map.delete(context, :system)
      "bad_system" -> %{context | system: :prepared}
      "bad_messages_build" -> %{context | messages: nil}
      text when text in ["improper_build", "improper_tools_build"] -> improper(text, context)
      _ -> %{context | system: "prepared"}
    end
  end

  # `++` makes the improper list: Dialyzer rejects a literal one.
  defp improper("improper_build", context), do: %{context | messages: context.messages ++ :tail}
  defp improper("improper_tools_build", context), do: %{context | tools: [:tool] ++ :tail}

  defp block(opts) do
    ctl = Process.whereis(Helyx.Test.Connected.controller(opts[:core]))
    if ctl, do: send(ctl, {:preparing, self()})
    Process.sleep(:infinity)
  end
end

defmodule Helyx.Test.PrepareCompaction do
  @moduledoc false
  # Keeps the context, unless the last user message is "nil_compact" (it
  # returns nil), "bad_compact" (it returns a map), "forged_compact" (a
  # struct without :system), "bad_system_compact" (a system prompt that is
  # not a string), "raw_system_compact" (a system prompt that is not valid
  # UTF-8), "bad_messages" (the messages are not a list),
  # "improper_compact" (the messages are an improper list), or
  # "improper_tools_compact" (the tools are an improper list).
  @behaviour Helyx.Compaction

  @impl true
  def compact(context, _opts) do
    case context.messages |> List.last() |> Helyx.Message.text() do
      "nil_compact" -> nil
      "bad_compact" -> Map.from_struct(context)
      "forged_compact" -> Map.delete(context, :system)
      "bad_messages" -> %{context | messages: nil}
      "improper_compact" -> %{context | messages: context.messages ++ :tail}
      "improper_tools_compact" -> %{context | tools: [:tool] ++ :tail}
      text -> system(text, context)
    end
  end

  defp system("bad_system_compact", context), do: %{context | system: :compacted}
  defp system("raw_system_compact", context), do: %{context | system: <<255>>}
  defp system(_text, context), do: context
end

defmodule Helyx.Test.PromptContext do
  @moduledoc false
  # Sets the system prompt from the last user message
  # (docs/features/turn-record.md): "prompt:<text>" gives <text>,
  # "bytes:<n>" gives <n> bytes that end in "é" (two bytes), "nil" gives
  # nil, "raw" gives bytes that are not UTF-8, "break" moves the session
  # file to "<path>.old" and puts a folder in its place, so its next write
  # fails, and gives
  # "same", as any other text does.
  @behaviour Helyx.ModelContext

  @impl true
  def build(context, opts) do
    last = context.messages |> Enum.filter(&(&1.role == :user)) |> List.last()
    text = Helyx.Message.text(last)
    if text == "break", do: break(opts)
    %{context | system: system(text)}
  end

  defp break(opts) do
    :ok = Helyx.Store.execute(Helyx.Core.store(opts[:core]), "PRAGMA query_only = ON")
  end

  defp system("prompt:" <> text), do: text

  defp system("bytes:" <> n),
    do: String.duplicate("x", String.to_integer(n) - 2) <> "é"

  defp system("nil"), do: nil
  defp system("raw"), do: <<255>>
  defp system(_text), do: "same"
end

defmodule Helyx.Test.Source do
  @moduledoc false
  # A tool source that the test drives: its source process tells the
  # observer of its Core that it runs, then runs each function that the
  # test sends it and answers with the result, and returns from `source/1`
  # at `:return`.
  # Every other message goes to the observer. A call of one of its tools
  # answers with the called name and whether `context/0` names this source.
  # A handle `{:test, observer, id}` is released with a message to the
  # observer; `{:stuck, id}` is never confirmed; `{:block, observer, id}`
  # waits for `:go` from the observer, up to its deadline.
  @behaviour Helyx.Tool

  @impl true
  def source(info) do
    observer = :persistent_term.get({__MODULE__, info.core})
    send(observer, {:source_up, self(), info})
    loop(observer)
  end

  defp loop(observer) do
    receive do
      {:do, from, fun} ->
        send(from, {:done, self(), fun.()})
        loop(observer)

      :return ->
        :returned

      message ->
        send(observer, {:source_got, self(), message})
        loop(observer)
    end
  end

  @impl true
  def run(_args, _cwd) do
    %{tool: tool, source: source} = Helyx.Tool.context()
    {:ok, "ran #{tool} from #{inspect(source)}"}
  end

  @impl true
  def release(handles, mode, deadline) do
    for handle <- handles, not released?(handle, mode, deadline), do: handle
  end

  defp released?({:test, observer, id}, mode, _deadline) do
    send(observer, {:released, id, mode})
    true
  end

  defp released?({:block, observer, id}, mode, deadline) do
    send(observer, {:releasing, id, self()})

    receive do
      :go -> send(observer, {:released, id, mode})
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> :ok
    end

    true
  end

  defp released?({:stuck, _id}, _mode, _deadline), do: false
end

defmodule Helyx.Test.Tool.InCall do
  @moduledoc false
  # Runs, in a tool call, the function that the test put for the session
  # (`put/2`), sends its result to the test, and answers with its inspect.
  use Helyx.Test.Tool, name: "in_call", description: "Runs the test's function."

  def put(session_id, fun), do: :persistent_term.put({__MODULE__, session_id}, {self(), fun})

  @impl true
  def run(_args, _cwd) do
    {test, fun} = :persistent_term.get({__MODULE__, Helyx.Tool.context().session_id})
    result = fun.()
    send(test, {:in_call, result})
    {:ok, inspect(result)}
  end
end
