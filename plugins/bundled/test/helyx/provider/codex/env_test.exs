defmodule Helyx.Provider.Codex.EnvTest do
  # The `env` option (docs/features/harness-no-state.md, "The environment
  # of the program"). No test prints a value: the fake compares them and
  # writes words.
  use ExUnit.Case, async: true

  import Helyx.Test.CodexFake
  import Helyx.Test.HarnessDriver

  alias Helyx.Provider.Codex

  @moduletag :tmp_dir
  setup {Helyx.Test.CodexFake, :setup_fake}

  @value "a b=c é"

  # Run 1 answers `initialize`, then writes `env.1` as the Claude Code test does.
  defp check(bin, home) do
    init_reply = [j(%{id: "@", result: %{userAgent: "fake", platformOs: "macos"}})]

    on(bin, 1, "initialize", init_reply, """
    { [ "$HELYX_TEST_751" = '#{@value}' ] && echo map; [ "$HOME" = '#{home}' ] && echo home
      [ "$CODEX_HOME" = '#{home}' ] && echo folder
      case "$PATH" in *test_dispatch*) echo inherited ;; esac; } > "$d/env.1"
    """)
  end

  test "launch merges env on top of inherited env and hides it from state inspect",
       %{bin: bin, work: work} do
    fresh(bin, 1, tid(), reply(tid(), "one"))
    check(bin, work)

    env = %{"HELYX_TEST_751" => @value, "HOME" => work, "CODEX_HOME" => work}
    {:ok, state} = connect(work, env: env)
    text = inspect(state)
    refute text =~ @value
    refute text =~ "HELYX_TEST_751"

    {_from, actions, state} = turn_on(state)
    {_actions, state} = pump(Codex, state, actions, &turn_ended?/1)
    close(state)

    assert runs(bin) == "1"
    seen = bin |> Path.join("env.1") |> File.read!() |> String.split()
    assert seen == ~w(map home folder inherited)
  end

  test "rejects invalid env maps and masks values on launch failure", %{work: work} do
    bad_keys = [nil, %{"A-B" => "v"}, %{"PWD" => "v"}]
    bad_vals = [%{"A" => ""}, %{"A" => "v\0w"}, %{"A" => <<0xFF>>}]

    for bad <- bad_keys ++ bad_vals do
      assert connect(work, env: bad) == {:error, {:invalid_option, :env}}, inspect(bad)
    end

    # As in the Claude Code test: perl stops before the marker, and its error lists PERL5LIB.
    env = %{"PERL5LIB" => "/tmp/HELYX_751_PRIVATE_CANARY", "PERL5OPT" => "-MHelyx751Missing"}
    assert {:error, {:not_started, text}} = connect(work, env: env)
    assert text =~ "<env>"
    refute text =~ "HELYX_751_PRIVATE_CANARY"
    refute text =~ "-MHelyx751Missing"

    # An env over the OS limit fails connect with an error that holds no value.
    assert connect(work, env: %{"HELYX_TEST_751" => String.duplicate("v", 1_100_000)}) ==
             {:error, {:not_started, "the perl watchdog gave no marker: "}}
  end
end
