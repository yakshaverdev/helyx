defmodule Helyx.Provider.HarnessConfigTest do
  # The config of `docs/features/usage-and-limits.md`, "Config", in the
  # harness providers. Not async: the tests set the `:models` app env.
  use ExUnit.Case, async: false

  import Helyx.Test.CodexFake
  import Helyx.Test.Events

  alias Helyx.Message
  alias Helyx.Provider.{ClaudeCode, Codex}
  alias Helyx.Usage

  @moduletag :tmp_dir

  setup do
    on_exit(fn -> Application.delete_env(:helyx_plugins, :models) end)
  end

  defp put_models(config), do: Application.put_env(:helyx_plugins, :models, config)

  test "a bad entry fails the start of the session with its key", %{tmp_dir: tmp} do
    put_models(%{"codex/m" => [context_window: 0], "claude-code/m" => [prices: [input: 1]]})

    assert Codex.init("m", [], cwd: tmp) ==
             {:error, {:bad_config, [:models, "codex/m", :context_window]}}

    assert ClaudeCode.init("m", [], cwd: tmp) ==
             {:error, {:bad_config, [:models, "claude-code/m", :prices, :output]}}
  end

  test "ClaudeCode configured with an API key reports :unknown billing rather than :subscription" do
    prior = System.get_env("ANTHROPIC_API_KEY")

    on_exit(fn ->
      if prior,
        do: System.put_env("ANTHROPIC_API_KEY", prior),
        else: System.delete_env("ANTHROPIC_API_KEY")
    end)

    System.put_env("ANTHROPIC_API_KEY", "sk-ant-test-fixture")
    status = ClaudeCode.status()
    assert status.kind == :harness
    assert status.model_info != []
    assert Enum.all?(status.model_info, &(&1.billing == :unknown))
  end

  describe "a Codex session" do
    setup {Helyx.Test.CodexFake, :setup_fake}

    # The fake's notification has no `modelContextWindow`: 12 input and 7
    # output tokens. Each notification needs a map `params` with a string
    # thread id and the running turn's id (research note); any other shape
    # leaves cost nil.
    test "applies window and :list cost from config and drops cost on malformed usage lines",
         %{bin: bin} = ctx do
      prices = [input: 2.0, output: 10.0]
      put_models(%{"codex/gpt-6-luna" => [context_window: 475_000, prices: prices]})
      fresh(bin, 1, tid(), reply(tid(), "Hi."))

      session = start(ctx)

      [%Message{role: :user}, %Message{role: :assistant, usage: priced}] =
        messages(prompt(session, "go"))

      Helyx.Test.SessionFile.stop(session)

      assert %Usage{input: 12, output: 7, context_window: 475_000, cost_kind: :list} = priced
      assert_in_delta priced.cost, (12 * 2.0 + 7 * 10.0) / 1_000_000, 1.0e-12

      put_models(%{"codex/gpt-6-luna" => [prices: prices]})
      method = "thread/tokenUsage/updated"
      last = %{inputTokens: 1000, outputTokens: 5}
      u = %{turnId: "turn1", tokenUsage: %{last: last}}

      bad_params = [u, nil, [u]] ++ Enum.map([nil, 42, ""], &Map.put(u, :threadId, &1))
      bad_thread = [%{method: method} | for(p <- bad_params, do: %{method: method, params: p})]

      bad_turns =
        for id <- [nil, 7, "turnX"],
            do: note(tid(), method, %{turnId: id, tokenUsage: %{last: last}})

      for {line, n} <- Enum.with_index(Enum.map(bad_thread, &j/1) ++ bad_turns, 2) do
        fresh(bin, n, tid(), [line | reply(tid(), "Hi.")])
        session = start(ctx)
        [_user, %Message{role: :assistant, usage: got}] = messages(prompt(session, "go"))
        Helyx.Test.SessionFile.stop(session)
        assert match?(%Usage{input: 12, output: 7, cost: nil, cost_kind: nil}, got), line
      end
    end
  end
end
