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
  test "applies :approval_hook rules, defaults, and fails closed on obsolete keys",
       %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    inside = Path.join(repo, "inside.txt")
    readable = Path.join(repo, "readable.txt")
    File.mkdir_p!(repo)
    File.write!(readable, "hello")

    core = __MODULE__.Core
    start_supervised!({Helyx.Core, name: core, plugins: CodingAgent.plugins()})

    cases = [
      %{
        label: "explicit deny rule overrides permission_mode",
        script: "rules",
        env: [rules: [[tool: "bash", action: :deny]]],
        mode: :auto_accept_edits,
        calls: [
          call("w1", "write", %{"path" => inside, "content" => "ok"}),
          call("b1", "bash", %{"command" => "echo hi"})
        ],
        expected: %{"w1" => false, "b1" => true}
      },
      %{
        label: "configured :default overrides permission_mode",
        script: "strict",
        env: [default: :deny],
        mode: :full_access,
        calls: [call("r1", "read", %{"path" => readable})],
        expected: %{"r1" => true}
      },
      %{
        label: "obsolete repo_root key fails closed",
        script: "obsolete",
        env: [repo_root: repo, default: :allow],
        mode: :full_access,
        calls: [call("r2", "read", %{"path" => readable})],
        expected: %{"r2" => true}
      }
    ]

    for c <- cases, do: run_case(core, repo, c)
    assert File.read!(inside) == "ok"
  end

  @tag :tmp_dir
  test "per-Core plugin_config isolates CodingAgent.Permissions and explicit nil shadows global env",
       %{tmp_dir: dir} do
    repo_a = Path.join(dir, "repo_a")
    repo_b = Path.join(dir, "repo_b")
    for p <- [repo_a, repo_b], do: File.mkdir_p!(p)

    # Global env denies everything; Core A denies bash only, Core B explicitly shadows with nil.
    Application.put_env(:helyx_plugins, :approval_hook, default: :deny)

    core_a = :"#{__MODULE__}.CoreA"
    core_b = :"#{__MODULE__}.CoreB"

    start_supervised!(
      {Helyx.Core,
       name: core_a,
       plugins: CodingAgent.plugins(),
       plugin_config: %{approval_hook: [rules: [[tool: "bash", action: :deny]]]}},
      id: core_a
    )

    start_supervised!(
      {Helyx.Core,
       name: core_b, plugins: CodingAgent.plugins(), plugin_config: %{approval_hook: nil}},
      id: core_b
    )

    in_a = Path.join(repo_a, "ok.txt")
    in_b = Path.join(repo_b, "ok.txt")

    :ok =
      Fake.script(core_a, "s", [
        [
          call("a1", "write", %{"path" => in_a, "content" => "a"}),
          call("a2", "bash", %{"command" => "echo nope"})
        ],
        ["done"]
      ])

    {:ok, sa} =
      Session.start(core_a, model: "fake/s", permission_mode: :auto_accept_edits, cwd: repo_a)

    {:ok, _, _} = Session.subscribe(sa, answers: true)
    :ok = Session.prompt(sa, "go")
    assert tool_errors(collect_until(:turn_end)) == %{"a1" => false, "a2" => true}

    :ok =
      Fake.script(core_b, "s", [
        [call("b1", "write", %{"path" => in_b, "content" => "b"})],
        ["done"]
      ])

    {:ok, sb} = Session.start(core_b, model: "fake/s", permission_mode: :full_access, cwd: repo_b)
    {:ok, _, _} = Session.subscribe(sb, answers: true)
    :ok = Session.prompt(sb, "go")
    assert tool_errors(collect_until(:turn_end)) == %{"b1" => false}
    assert File.read!(in_a) == "a"
    assert File.read!(in_b) == "b"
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
