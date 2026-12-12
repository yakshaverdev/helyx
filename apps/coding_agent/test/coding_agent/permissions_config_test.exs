defmodule CodingAgent.PermissionsConfigTest do
  # Not async: `:approval_hook` on `:helyx_plugins` is global application env.
  use ExUnit.Case, async: false

  import Helyx.Test.Events, only: [collect_until: 1]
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
  test "applies :approval_hook repo_root edit guard and rules in CodingAgent.Permissions", %{
    tmp_dir: dir
  } do
    repo = Path.join(dir, "repo")
    outside = Path.join(dir, "outside.txt")
    inside = Path.join(repo, "inside.txt")
    File.mkdir_p!(repo)

    Application.put_env(:helyx_plugins, :approval_hook,
      repo_root: repo,
      rules: [[tool: "bash", action: :deny]]
    )

    core = __MODULE__.Core
    start_supervised!({Helyx.Core, name: core, plugins: CodingAgent.plugins()})

    outside_write = %Helyx.Message.ToolCall{
      id: "w1",
      name: "write",
      arguments: %{"path" => outside, "content" => "nope"}
    }

    inside_write = %Helyx.Message.ToolCall{
      id: "w2",
      name: "write",
      arguments: %{"path" => inside, "content" => "ok"}
    }

    denied_bash = %Helyx.Message.ToolCall{
      id: "b1",
      name: "bash",
      arguments: %{"command" => "echo hi"}
    }

    :ok =
      Helyx.Provider.Fake.script(core, "guarded", [
        [outside_write, inside_write, denied_bash],
        ["done"]
      ])

    {:ok, session} =
      Session.start(core, model: "fake/guarded", permission_mode: :auto_accept_edits, cwd: repo)

    {:ok, _, _} = Session.subscribe(session, answers: true)
    :ok = Session.prompt(session, "go")
    events = collect_until(:turn_end)

    refute File.exists?(outside)
    assert File.read!(inside) == "ok"

    assert Enum.any?(events, fn
             %{
               type: :tool_execution_end,
               data: %{message: %{tool_call_id: "b1", is_error: true}}
             } ->
               true

             _ ->
               false
           end)

    assert Enum.any?(events, fn
             %{
               type: :tool_execution_end,
               data: %{message: %{tool_call_id: "w1", is_error: true}}
             } ->
               true

             _ ->
               false
           end)
  end

  @tag :tmp_dir
  test "enforces :bash_outside_repo independently of :default", %{
    tmp_dir: dir
  } do
    repo = Path.join(dir, "repo")
    inside = Path.join(repo, "inside.txt")
    outside = Path.join(dir, "secret.txt")
    File.mkdir_p!(repo)
    File.write!(inside, "ok")
    File.write!(outside, "secret")

    Application.put_env(:helyx_plugins, :approval_hook,
      repo_root: repo,
      bash_outside_repo: :deny,
      default: :allow
    )

    core = __MODULE__.BashOutsideCore
    start_supervised!({Helyx.Core, name: core, plugins: CodingAgent.plugins()})

    bash_out = %Helyx.Message.ToolCall{
      id: "bo1",
      name: "bash",
      arguments: %{"command" => "cat #{outside}"}
    }

    bash_in = %Helyx.Message.ToolCall{
      id: "bi1",
      name: "bash",
      arguments: %{"command" => "cat inside.txt"}
    }

    :ok = Helyx.Provider.Fake.script(core, "bash_guard", [[bash_out, bash_in], ["done"]])

    {:ok, session} =
      Session.start(core, model: "fake/bash_guard", permission_mode: :full_access, cwd: repo)

    {:ok, _, _} = Session.subscribe(session, answers: true)
    :ok = Session.prompt(session, "go")
    events = collect_until(:turn_end)

    assert Enum.any?(events, fn
             %{
               type: :tool_execution_end,
               data: %{message: %{tool_call_id: "bo1", is_error: true}}
             } ->
               true

             _ ->
               false
           end)

    assert Enum.any?(events, fn
             %{
               type: :tool_execution_end,
               data: %{message: %{tool_call_id: "bi1", is_error: false}}
             } ->
               true

             _ ->
               false
           end)
  end

  @tag :tmp_dir
  test "applies configured :default in CodingAgent.Permissions", %{
    tmp_dir: dir
  } do
    repo = Path.join(dir, "repo")
    inside = Path.join(repo, "inside.txt")
    File.mkdir_p!(repo)
    File.write!(inside, "hello")

    Application.put_env(:helyx_plugins, :approval_hook,
      repo_root: repo,
      default: :deny
    )

    core = __MODULE__.DefaultsCore
    start_supervised!({Helyx.Core, name: core, plugins: CodingAgent.plugins()})

    read_call = %Helyx.Message.ToolCall{
      id: "r1",
      name: "read",
      arguments: %{"path" => inside}
    }

    :ok = Helyx.Provider.Fake.script(core, "strict", [[read_call], ["done"]])

    {:ok, session} =
      Session.start(core, model: "fake/strict", permission_mode: :full_access, cwd: repo)

    {:ok, _, _} = Session.subscribe(session, answers: true)
    :ok = Session.prompt(session, "go")
    events = collect_until(:turn_end)

    assert Enum.any?(events, fn
             %{
               type: :tool_execution_end,
               data: %{message: %{tool_call_id: "r1", is_error: true}}
             } ->
               true

             _ ->
               false
           end)
  end
end
