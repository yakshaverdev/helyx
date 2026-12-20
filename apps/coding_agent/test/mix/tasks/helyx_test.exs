defmodule Mix.Tasks.HelyxTest do
  # Not async: the sessions directory is application env, and the task
  # starts a server in this VM, under its default name.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Helyx.Store
  alias Helyx.Test.SessionFile

  describe "a resume error is one line: a sentence for a wire code, a term for any other" do
    @describetag :tmp_dir

    # The task has no terminal here. Every case fails before the TUI starts.
    setup %{tmp_dir: dir} do
      File.chmod!(dir, 0o700)
      Application.put_env(:coding_agent, :sessions_dir, dir)
      on_exit(fn -> Application.delete_env(:coding_agent, :sessions_dir) end)

      on_exit(fn ->
        if server = Process.whereis(CodingAgent.Serve),
          do: Task.Supervisor.terminate_child(CodingAgent.Servers, server)
      end)

      # A session with no message is not resumed, so the session has a prompt.
      id = Helyx.Session.Id.new()

      SessionFile.with_store(dir, fn store ->
        {:ok, handle} = SessionFile.create(store, id, dir, "fake/echo")
        SessionFile.append_message(handle, Helyx.Message.user("hi"))
      end)

      %{id: id}
    end

    # The task stops Mix with status 1 after one line on stderr. An open that
    # takes over 500 ms writes the line of the wait first
    # (docs/features/tui-attach.md, decision 17).
    defp message(args) do
      stderr =
        capture_io(:stderr, fn ->
          assert catch_exit(Mix.Tasks.Helyx.run(args)) == {:shutdown, 1}
        end)

      lines = String.split(stderr, "\n", trim: true)
      start = "helyx: could not start the agent: "

      assert ["helyx: could not start the agent: " <> rest] =
               Enum.filter(lines, &String.starts_with?(&1, start))

      rest
    end

    defp resume_message(dir), do: message([dir, "--resume"])

    # The TUI asks the server, whose `start_failed` holds the term of an
    # error that the wire has no code for (docs/features/tui-attach.md,
    # Accepted holes): still one line on stderr.
    defp term(args) do
      rest = message(args)
      assert "{" <> _ = rest
      refute rest =~ "\n"
      rest
    end

    test "an atom: no saved session", %{tmp_dir: dir, id: id} do
      SessionFile.with_store(dir, fn store ->
        :ok = Store.execute(store, "DELETE FROM sessions WHERE id = ?1", [id])
      end)

      assert resume_message(dir) ==
               "no saved session for this directory; start one without --resume"
    end

    test "a tagged text: a damaged entry", %{tmp_dir: dir, id: id} do
      SessionFile.with_store(dir, fn store ->
        :ok = Store.append_entry(store, id, "bogus", %{"type" => "bogus"})
      end)

      assert term([dir, "--resume"]) =~ "{:invalid_entry, "
    end

    test "a tagged text: an exception message of many lines", %{tmp_dir: dir, id: id} do
      SessionFile.with_store(dir, fn store ->
        :ok =
          Store.append_entry(store, id, "message", %{
            "type" => "message",
            "id" => "message00001",
            "role" => "user",
            "origin" => %{"kind" => "user", "id" => nil}
          })
      end)

      assert term([dir, "--resume"]) =~ "{:invalid_entry, "
    end

    test "a saved model ref that is not valid", %{tmp_dir: dir, id: id} do
      SessionFile.with_store(dir, fn store ->
        :ok =
          Store.append_entry(store, id, "model_change", %{
            "type" => "model_change",
            "model" => "nope"
          })
      end)

      assert resume_message(dir) == "the model ref is not valid; use provider/model"
    end
  end
end
