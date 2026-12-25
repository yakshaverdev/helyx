defmodule Mix.Tasks.HelyxTest do
  # Not async: sessions_dir is application env and the task starts CodingAgent.Serve.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  import ExUnit.CaptureIO

  alias Helyx.Store
  alias Helyx.Test.SessionFile

  defp stop_server do
    if server = Process.whereis(CodingAgent.Serve),
      do: Task.Supervisor.terminate_child(CodingAgent.Servers, server)
  end

  defp resume_error(dir) do
    stderr =
      capture_io(:stderr, fn ->
        assert CodingAgent.Test.PrintEnv.run(fn ->
                 CodingAgent.CLI.main(["-p", "hi", dir, "--resume"], & &1)
               end) == 1
      end)

    lines =
      stderr
      |> String.split("\n", trim: true)
      |> Enum.filter(&String.starts_with?(&1, "helyx: could not start the agent: "))

    assert ["helyx: could not start the agent: " <> rest] = lines
    rest
  end

  defp mutate(store, id, :delete),
    do: :ok = Store.execute(store, "DELETE FROM sessions WHERE id = ?1", [id])

  defp mutate(store, id, {type, data}), do: :ok = Store.append_entry(store, id, type, data)

  defp check_error(rest, :exact, expected, label), do: assert(rest == expected, label)

  defp check_error(rest, :term, expected, label) do
    assert String.starts_with?(rest, "{") and not String.contains?(rest, "\n"), label
    assert rest =~ expected, label
  end

  test "runs --version and formats resume errors as one stderr line", %{tmp_dir: dir} do
    on_exit(fn ->
      stop_server()
      Application.delete_env(:coding_agent, :sessions_dir)
    end)

    assert capture_io(fn -> assert Mix.Tasks.Helyx.run(["--version"]) == :ok end) =~ "helyx "

    assert capture_io(:stderr, fn ->
             assert catch_exit(Mix.Tasks.Helyx.run(["--bogus"])) == {:shutdown, 1}
           end) =~ "helyx: unknown option"

    bad_msg = %{
      "type" => "message",
      "id" => "message00001",
      "role" => "user",
      "origin" => %{"kind" => "user", "id" => nil}
    }

    for {name, mutation, kind, expected} <- [
          {:missing, :delete, :exact,
           "no saved session for this directory; start one without --resume"},
          {:damaged, {"bogus", %{"type" => "bogus"}}, :term, "{:invalid_entry, "},
          {:multiline, {"message", bad_msg}, :term, "{:invalid_entry, "},
          {:bad_model, {"model_change", %{"type" => "model_change", "model" => "nope"}}, :exact,
           "the model ref is not valid; use provider/model"}
        ] do
      case_dir = Path.join(dir, Atom.to_string(name))
      File.mkdir_p!(case_dir)
      File.chmod!(case_dir, 0o700)
      Application.put_env(:coding_agent, :sessions_dir, case_dir)
      id = Helyx.Session.Id.new()

      SessionFile.with_store(case_dir, fn store ->
        {:ok, handle} = SessionFile.create(store, id, case_dir, "fake/echo")
        SessionFile.append_message(handle, Helyx.Message.user("hi"))
        mutate(store, id, mutation)
      end)

      check_error(resume_error(case_dir), kind, expected, "#{name}")
      stop_server()
    end
  end
end
