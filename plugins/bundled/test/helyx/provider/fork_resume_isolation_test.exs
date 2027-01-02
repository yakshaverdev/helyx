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
end
