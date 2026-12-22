defmodule Helyx.Provider.ClaudeCode.EnvTest do
  # The `env` option (docs/features/harness-no-state.md, "The environment
  # of the program"). No test prints a value: the fake compares them and
  # writes words.
  use ExUnit.Case, async: true

  import Helyx.Test.ClaudeCodeFake
  import Helyx.Test.HarnessDriver

  alias Helyx.{Message, Session}
  alias Helyx.Provider.ClaudeCode

  @moduletag :tmp_dir

  setup {Helyx.Test.ClaudeCodeFake, :setup_fake}

  @value "a b=c é"

  # The list of docs/features/harness-no-state.md, "The check": the shell
  # of the launch or the OS sets these names itself.
  @shell_names ~w(BASH BASHOPTS BASHPID BASH_ARGV0 BASH_COMMAND BASH_EXECUTION_STRING
                  BASH_MONOSECONDS BASH_SUBSHELL BASH_VERSINFO BASH_VERSION CDPATH COMP_WORDBREAKS
                  ENV EPOCHREALTIME EPOCHSECONDS HISTCMD IFS LINENO OLDPWD OPTERR OPTIND
                  POSIXLY_CORRECT PPID PS1 PS2 PS4 PWD RANDOM SHELLOPTS SHLVL SRANDOM XPC_FLAGS
                  XPC_SERVICE_NAME)

  # perl reads PERL5LIB and PERL5OPT itself: a module that is not there
  # stops it before the marker, and its error lists the folders of
  # PERL5LIB (the merge gate of #751). The checks print no text: perl's
  # output can quote the machine's own variables.
  @perl_env %{"PERL5LIB" => "/tmp/HELYX_751_PRIVATE_CANARY", "PERL5OPT" => "-MHelyx751Missing"}
  @perl_canaries ["HELYX_751_PRIVATE_CANARY", "-MHelyx751Missing"]

  # Program `n` writes `env.n`: `map` when it has the value of the map,
  # `home` when it has `home` in place of the inherited HOME, `folder`
  # when its state folder is `home`, and `inherited` when it has the PATH
  # that the test helper gives the BEAM. Then it runs `tail`.
  defp check(bin, n, home, tail \\ "") do
    File.write!(Path.join(bin, "start.#{n}"), """
    { [ "$HELYX_TEST_751" = '#{@value}' ] && echo map; [ "$HOME" = '#{home}' ] && echo home
      [ "$CLAUDE_CONFIG_DIR" = '#{home}' ] && echo folder
      case "$PATH" in *test_dispatch*) echo inherited ;; esac; } > "$d/env.#{n}"
    #{tail}
    """)
  end

  defp run_session(ctx, env) do
    opts = [model: "claude-code/haiku", cwd: ctx.work, provider_opts: [env: env]]
    {:ok, session} = Session.start(ctx.core, opts)
    {:ok, _, _} = Session.subscribe(session)
    ExUnit.CaptureLog.with_log(fn -> prompt(session, "go") end)
  end

  defp failed_start(cwd, env) do
    ctx = %Helyx.Context{messages: [Message.user("x")]}
    state = harness(cwd, env: env)
    {_, [{:reply, _, {:error, {:not_started, text}}}], _} = request(state, {:turn, "t1", ctx})
    text
  end

  defp assert_masked(text, expected, forbidden, label) do
    assert Enum.all?(expected, &(text =~ &1)), "#{label}: expected masked token"
    refute Enum.any?(forbidden, &(text =~ &1)), "#{label}: leaked secret value"
  end

  test "every launch gets the map on top of the inherited environment", %{bin: bin, work: work} do
    # Program 1 has lost the stored harness session, and program 2 is the fresh
    # one in its place.
    script(bin, "lost", [lost(sid())], "exit 1\n")
    check(bin, 1, work, ~s(. "$d/lost"))
    check(bin, 2, work)
    turn(bin, 2, 1, reply("two"))

    env = %{"HELYX_TEST_751" => @value, "HOME" => work, "CLAUDE_CONFIG_DIR" => work}
    state = harness(work, env: env, resume_id: stored(sid()))
    ctx = %Helyx.Context{system: "A", messages: [Message.user("x")]}
    {_from, actions, state} = request(state, {:turn, "t1", ctx})
    {actions, state} = pump(ClaudeCode, state, actions, &ended?/1)
    closed(state)

    assert [{:resume_id, _, 0}, {:text_delta, "two"} | _] = events_of(actions)
    assert programs(bin) == "2"

    for n <- 1..2 do
      seen = bin |> Path.join("env.#{n}") |> File.read!() |> String.split()
      assert seen == ["map", "home", "folder", "inherited"]
    end
  end

  test "rejects invalid env maps, keys, values, and shell/OS-owned names", %{work: work} do
    bad_keys = ["", "A=B", "A\0B", "A-B", "1A", "IFS", "É", <<0xFF>>, :a] ++ @shell_names
    bad_vals = ["", "v\0w", <<0xFF>>, 1]

    invalid =
      [nil, [{"A", "v"}], %URI{}] ++
        Enum.map(bad_keys, &%{&1 => "v"}) ++ Enum.map(bad_vals, &%{"A" => &1})

    for bad <- invalid do
      assert ClaudeCode.init("haiku", [], cwd: work, env: bad) ==
               {:error, {:invalid_option, :env}}
    end
  end

  # A tool result that is not text breaks the contract: the provider
  # process crashes and writes its crash report, and the turn fails.
  test "hides env keys and values from state inspect, session events, and crash logs",
       %{bin: bin, work: work} = ctx do
    env = %{"HELYX_TEST_751" => @value}
    secrets = [@value, "HELYX_TEST_751"]
    assert_masked(inspect(harness(work, env: env)), [], secrets, "state inspect")

    turn(bin, 1, 1, begin() ++ [tool_use("toolu_01", %{}), tool_result("toolu_01", 17)])
    {events, log} = run_session(ctx, env)
    assert [%{outcome: :error}] = for(%{type: :turn_end, data: data} <- events, do: data)
    assert log =~ "turn failed"
    assert_masked(log <> inspect(events), [], secrets, "crash log and events")
  end

  test "masks env values in failed-start errors across OS limits, perl, and locale",
       %{work: work} = ctx do
    # The OS bounds argv and the environment together; 1,100,000 bytes is
    # over the 1,048,576 of macOS and the 131,072 of one Linux string.
    over_limit = %{"HELYX_TEST_751" => String.duplicate("v", 1_100_000)}
    assert failed_start(work, over_limit) == "the perl watchdog gave no marker: "

    # The read of perl's output stops at 4,096 bytes (Codex review of #751,
    # round 5); overlapping values in a missing folder name are masked as one;
    # perl's locale warning quotes LC_ALL before the missing-folder failure.
    long_lib = "/tmp/HELYX_751_LONG_" <> String.duplicate("x", 100_000)
    overlap_dir = Path.join(work, "gone-AAAbbbCCC-end")
    overlap_env = %{"HELYX_A" => "AAAbbb", "HELYX_B" => "bbbCCC"}
    locale_dir = Path.join(work, "missing")

    for {label, cwd, env, expected, forbidden} <- [
          {"perl", work, @perl_env, ["<env>"], @perl_canaries},
          {"truncated", work, %{@perl_env | "PERL5LIB" => long_lib}, [], ["HELYX_751_LONG"]},
          {"overlap", overlap_dir, overlap_env, ["gone-<env>-end"], []},
          {"locale", locale_dir, %{"LC_ALL" => "zz_ZZ.HELYX751"}, [~s("<env>")], ["HELYX751"]}
        ] do
      assert_masked(failed_start(cwd, env), expected, forbidden, label)
    end

    {events, log} = run_session(ctx, @perl_env)
    errors = for %{type: :turn_end, data: %{outcome: :error, error: error}} <- events, do: error
    assert_masked(Enum.join(errors, "\n"), ["<env>"], [], "session turn_end")
    assert_masked(log <> inspect(events), [], @perl_canaries, "session log and events")
  end
end
