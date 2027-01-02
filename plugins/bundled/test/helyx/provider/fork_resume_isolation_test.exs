defmodule Helyx.Provider.ForkResumeIsolationTest do
  # Regression tests for #1220: forked sessions must never reuse or mutate the
  # source session's CLI harness resume_id or transcript (ClaudeCode and Codex).
  use ExUnit.Case, async: true

  alias Helyx.{Core, Message, Session, Sessions, Store}
  alias Helyx.Test.{ClaudeCodeFake, CodexFake, Events}

  @moduletag :tmp_dir

  defp prompt_events(session, text) do
    {:ok, _snap, ref} = Session.subscribe(session)
    :ok = Session.prompt(session, text)
    events = Events.collect_until(:turn_end)
    Process.demonitor(ref, [:flush])
    events
  end

  describe "ClaudeCode harness isolation" do
    setup {ClaudeCodeFake, :setup_fake}

    test "forked ClaudeCode session starts fresh without --resume and leaves parent resume_id untouched",
         %{core: core, bin: bin, work: work} = ctx do
      ClaudeCodeFake.turn(bin, 1, 1, ClaudeCodeFake.reply("Parent reply."))
      ClaudeCodeFake.turn(bin, 2, 1, ClaudeCodeFake.reply("Fork reply."))

      parent = ClaudeCodeFake.start(ctx)
      parent_events = prompt_events(parent, "parent prompt")

      assert [%{provider: "claude-code", resume_id: parent_rid, lost: false, cut: 0}] =
               Events.of_type(parent_events, :resume_id)

      refute ClaudeCodeFake.resume_flag?(bin, 1)

      {:ok, fork} =
        Sessions.fork(core, parent.id,
          permission_mode: :full_access,
          provider_opts: [path: bin]
        )

      fork_events = prompt_events(fork, "fork follow-up")

      assert [%{provider: "claude-code", resume_id: fork_rid, lost: false, cut: 0}] =
               Events.of_type(fork_events, :resume_id)

      # Fork must launch a fresh CLI session (no --resume) with a distinct session id.
      refute ClaudeCodeFake.resume_flag?(bin, 2)
      assert fork_rid != parent_rid

      assert "--session-id=#{ClaudeCodeFake.bare(fork_rid)}" in ClaudeCodeFake.args(bin, 2)
      refute "--session-id=#{ClaudeCodeFake.bare(parent_rid)}" in ClaudeCodeFake.args(bin, 2)

      # Forked process replays the parent's prior transcript before the new user prompt.
      stdin2 = ClaudeCodeFake.stdin(bin, 2)
      assert Enum.any?(stdin2, &(JSON.encode!(&1) =~ "parent prompt"))
      assert Enum.any?(stdin2, &(JSON.encode!(&1) =~ "fork follow-up"))

      # Parent's persisted resume_id and transcript remain untouched.
      store = Core.store(core)
      {:ok, parent_resumed} = Store.load_session(store, parent.id, work)
      assert parent_resumed.resume_ids == %{"claude-code" => {parent_rid, 0, nil}}

      assert Enum.map(parent_resumed.messages, &Message.text/1) == [
               "parent prompt",
               "Parent reply."
             ]

      {:ok, fork_resumed} = Store.load_session(store, fork.id, work)

      assert fork_resumed.parent == %{
               kind: :fork,
               id: parent.id,
               at: List.last(parent_resumed.messages).id
             }

      assert fork_resumed.resume_ids == %{"claude-code" => {fork_rid, 1, nil}}
      assert length(fork_resumed.messages) == 4
    end
  end

  describe "Codex harness isolation" do
    setup {CodexFake, :setup_fake}

    test "forked Codex session calls thread/start instead of thread/resume and leaves parent thread untouched",
         %{core: core, bin: bin, work: work} = ctx do
      require CodexFake

      CodexFake.fresh(bin, 1, CodexFake.tid(), CodexFake.reply(CodexFake.tid(), "Parent reply."))

      CodexFake.fresh(
        bin,
        2,
        CodexFake.fresh_tid(),
        CodexFake.reply(CodexFake.fresh_tid(), "Fork reply.")
      )

      parent = CodexFake.start(ctx)
      parent_events = prompt_events(parent, "parent prompt")

      assert [%{provider: "codex", resume_id: CodexFake.stored_tid(), lost: false, cut: 0}] =
               Events.of_type(parent_events, :resume_id)

      {:ok, fork} =
        Sessions.fork(core, parent.id,
          permission_mode: :full_access,
          provider_opts: [path: bin]
        )

      fork_events = prompt_events(fork, "fork follow-up")

      assert [
               %{
                 provider: "codex",
                 resume_id: CodexFake.stored_fresh_tid(),
                 lost: false,
                 cut: 0
               }
             ] = Events.of_type(fork_events, :resume_id)

      # Fork starts a brand-new Codex thread and never calls thread/resume on parent's tid.
      assert CodexFake.request(bin, 2, "thread/start") != nil
      assert CodexFake.request(bin, 2, "thread/resume") == nil

      # Replayed history + new prompt are sent to the fresh thread id.
      stdin2 = CodexFake.stdin(bin, 2)
      assert Enum.any?(stdin2, &(JSON.encode!(&1) =~ "parent prompt"))

      assert %{
               "params" => %{
                 "threadId" => CodexFake.fresh_tid(),
                 "input" => [%{"text" => "fork follow-up"}]
               }
             } = CodexFake.request(bin, 2, "turn/start")

      # Parent's persisted resume_id and transcript remain untouched.
      store = Core.store(core)
      {:ok, parent_resumed} = Store.load_session(store, parent.id, work)
      assert parent_resumed.resume_ids == %{"codex" => {CodexFake.stored_tid(), 0, nil}}

      assert Enum.map(parent_resumed.messages, &Message.text/1) == [
               "parent prompt",
               "Parent reply."
             ]

      {:ok, fork_resumed} = Store.load_session(store, fork.id, work)

      assert fork_resumed.parent == %{
               kind: :fork,
               id: parent.id,
               at: List.last(parent_resumed.messages).id
             }

      assert fork_resumed.resume_ids == %{"codex" => {CodexFake.stored_fresh_tid(), 1, nil}}
      assert length(fork_resumed.messages) == 4
    end
  end

  describe "ACP (OpenCode) harness isolation and history replay" do
    @acp_fake ~S"""
    #!/usr/bin/perl
    use strict; use JSON::PP;
    my $d = $0; $d =~ s{/[^/]*$}{};
    my $run = 1;
    if (open(my $c, '<', "$d/count")) { $run = (<$c> || 0) + 1; close $c; }
    open(my $cw, '>', "$d/count"); print $cw $run; close $cw;
    my $sid = "ses_$run";
    $| = 1;
    while (my $line = <STDIN>) {
      open(my $l, '>>', "$d/stdin.$run"); print $l $line; close $l;
      my $o = eval { decode_json($line) } or next;
      my $m = $o->{method} // '';
      my $id = $o->{id};
      if ($m eq 'initialize') {
        print encode_json({jsonrpc => '2.0', id => $id,
          result => {protocolVersion => 1,
            agentCapabilities => {loadSession => JSON::PP::true}}}) . "\n";
      } elsif ($m eq 'session/new') {
        print encode_json({jsonrpc => '2.0', id => $id, result => {sessionId => $sid}}) . "\n";
      } elsif ($m eq 'session/set_config_option') {
        print encode_json({jsonrpc => '2.0', id => $id,
          result => {configOptions => [{id => 'model', category => 'model',
            currentValue => 'opencode-go/glm-5.3'}]}}) . "\n";
      } elsif ($m eq 'session/prompt') {
        my $reply = $run == 1 ? "Parent ACP reply." : "Fork ACP reply.";
        print encode_json({jsonrpc => '2.0', method => 'session/update',
          params => {sessionId => $sid, update => {sessionUpdate => 'agent_message_chunk',
            content => {type => 'text', text => $reply}}}}) . "\n";
        print encode_json({jsonrpc => '2.0', id => $id, result => {stopReason => 'end_turn'}}) . "\n";
      }
    }
    """

    test "forked OpenCode ACP session starts fresh via session/new, replays history with cut 0, and leaves parent untouched",
         %{tmp_dir: tmp} do
      Helyx.Test.Hands.fake()
      bin = Path.join(tmp, "acp_bin")
      File.mkdir_p!(bin)
      exe = Path.join(bin, "opencode")
      File.write!(exe, @acp_fake)
      File.chmod!(exe, 0o755)

      work = Path.join(tmp, "work")
      File.mkdir_p!(work)
      sessions = Path.join(tmp, "sessions")
      core = :"core_acp_fork_#{System.unique_integer([:positive])}"

      start_supervised!(
        {Helyx.Core, name: core, plugins: [Helyx.Provider.OpenCode], sessions_dir: sessions}
      )

      {:ok, parent} =
        Sessions.start(core,
          model: "opencode/opencode-go/glm-5.3",
          cwd: work,
          permission_mode: :full_access,
          provider_opts: [program: exe]
        )

      parent_events = prompt_events(parent, "parent acp prompt")
      expected_parent_rid = Helyx.Provider.OpenCode.stored_id("ses_1")

      assert [%{provider: "opencode", resume_id: ^expected_parent_rid, lost: false, cut: 0}] =
               Events.of_type(parent_events, :resume_id)

      {:ok, fork} =
        Sessions.fork(core, parent.id,
          permission_mode: :full_access,
          provider_opts: [program: exe]
        )

      fork_events = prompt_events(fork, "fork acp follow-up")
      expected_fork_rid = Helyx.Provider.OpenCode.stored_id("ses_2")

      assert [%{provider: "opencode", resume_id: ^expected_fork_rid, lost: false, cut: 0}] =
               Events.of_type(fork_events, :resume_id)

      stdin2 =
        bin
        |> Path.join("stdin.2")
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.map(&JSON.decode!/1)

      assert Enum.any?(stdin2, &(&1["method"] == "session/new"))
      refute Enum.any?(stdin2, &(&1["method"] == "session/load"))

      [%{"params" => %{"sessionId" => "ses_2", "prompt" => prompt_blocks}}] =
        Enum.filter(stdin2, &(&1["method"] == "session/prompt"))

      assert [%{"text" => history_block}, %{"text" => "fork acp follow-up"}] = prompt_blocks
      assert history_block =~ "<conversation-history>"
      assert history_block =~ "parent acp prompt"
      assert history_block =~ "Parent ACP reply."

      store = Core.store(core)
      {:ok, parent_resumed} = Store.load_session(store, parent.id, work)
      assert parent_resumed.resume_ids == %{"opencode" => {expected_parent_rid, 0, nil}}

      assert Enum.map(parent_resumed.messages, &Message.text/1) == [
               "parent acp prompt",
               "Parent ACP reply."
             ]

      {:ok, fork_resumed} = Store.load_session(store, fork.id, work)
      assert fork_resumed.resume_ids == %{"opencode" => {expected_fork_rid, 1, nil}}
      assert length(fork_resumed.messages) == 4
    end
  end
end
