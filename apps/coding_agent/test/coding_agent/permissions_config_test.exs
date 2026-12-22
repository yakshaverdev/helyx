defmodule CodingAgent.PermissionsConfigTest do
  # Not async: `:approval_hook` on `:helyx_plugins` is global application env.
  use ExUnit.Case, async: false

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]

  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Session

  setup do
    previous = Application.fetch_env(:helyx_plugins, :approval_hook)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:helyx_plugins, :approval_hook, value)
        :error -> Application.delete_env(:helyx_plugins, :approval_hook)
      end
    end)

    :ok
  end

  @tag :tmp_dir
  test "applies :approval_hook guard, rules, and defaults", %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    outside = Path.join(dir, "outside.txt")
    secret = Path.join(dir, "secret.txt")
    inside = Path.join(repo, "inside.txt")
    readable = Path.join(repo, "readable.txt")
    File.mkdir_p!(repo)
    File.write!(readable, "hello")
    File.write!(secret, "secret")

    core = __MODULE__.Core
    start_supervised!({Helyx.Core, name: core, plugins: CodingAgent.plugins()})

    cases = [
      %{
        label: "repo_root edit guard and rules",
        script: "guarded",
        env: [repo_root: repo, rules: [[tool: "bash", action: :deny]]],
        mode: :auto_accept_edits,
        calls: [
          call("w1", "write", %{"path" => outside, "content" => "nope"}),
          call("w2", "write", %{"path" => inside, "content" => "ok"}),
          call("b1", "bash", %{"command" => "echo hi"})
        ],
        expected: %{"w1" => true, "w2" => false, "b1" => true}
      },
      %{
        label: ":bash_outside_repo independent of :default",
        script: "bash_guard",
        env: [repo_root: repo, bash_outside_repo: :deny, default: :allow],
        mode: :full_access,
        calls: [
          call("bo1", "bash", %{"command" => "cat #{secret}"}),
          call("bi1", "bash", %{"command" => "cat readable.txt"})
        ],
        expected: %{"bo1" => true, "bi1" => false}
      },
      %{
        label: "configured :default overrides permission_mode",
        script: "strict",
        env: [repo_root: repo, default: :deny],
        mode: :full_access,
        calls: [call("r1", "read", %{"path" => readable})],
        expected: %{"r1" => true}
      }
    ]

    for c <- cases, do: run_case(core, repo, c)

    refute File.exists?(outside)
    assert File.read!(inside) == "ok"
  end

  defp run_case(core, repo, c) do
    Application.put_env(:helyx_plugins, :approval_hook, c.env)
    :ok = Fake.script(core, c.script, [c.calls, ["done"]])
    opts = [model: "fake/#{c.script}", permission_mode: c.mode, cwd: repo]
    {:ok, session} = Session.start(core, opts)
    {:ok, _, _} = Session.subscribe(session, answers: true)
    :ok = Session.prompt(session, "go")
    assert tool_errors(collect_until(:turn_end)) == c.expected, c.label
  end

  defp call(id, name, args), do: %ToolCall{id: id, name: name, arguments: args}

  defp tool_errors(events) do
    events
    |> of_type(:tool_execution_end)
    |> Map.new(&{&1.message.tool_call_id, &1.message.is_error})
  end
end
