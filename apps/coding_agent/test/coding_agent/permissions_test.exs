defmodule CodingAgent.PermissionsTest do
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]
  alias Helyx.Session

  defmodule Native do
    @moduledoc false
    @behaviour Helyx.Provider

    @impl true
    def id, do: "native"

    @impl true
    def init(_, _, _), do: {:ok, Process.whereis(__MODULE__)}

    @impl true
    def request({:turn, id, _}, from, test) do
      call = %Helyx.Message.ToolCall{id: "c", name: "read", arguments: %{}}

      {:ok,
       [
         {:reply, from, :ok},
         {:event, id, {:tool_call, call}},
         {:event, id, {:approval, "a", "c"}}
       ], test}
    end

    def request({:approval, _, "a", decision}, from, test) do
      send(test, {:decision, decision})
      {:ok, [{:reply, from, :ok}], test}
    end

    def request(_, from, test), do: {:ok, [{:reply, from, :ok}], test}

    @impl true
    def info(_, test), do: {:ok, [], test}
  end

  test "a provider cannot bypass supervision with the name of a read-only tool" do
    Process.register(self(), Native)
    core = __MODULE__.Core
    start_supervised!({Helyx.Core, name: core, plugins: [Native | CodingAgent.plugins()]})
    {:ok, session} = Session.start(core, model: "native/test", permission_mode: :supervised)
    {:ok, _, _} = Session.subscribe(session, answers: true)
    :ok = Session.prompt(session, "go")
    [ask] = collect_until(:ask) |> of_type(:ask)
    refute_received {:decision, _}
    :ok = Session.answer(session, ask.ask_id, %{"decision" => "deny"})
    assert_receive {:decision, {:deny, _}}
  end

  @tag :tmp_dir
  test "the coding agent waits for approval before writing on its first supervised turn", %{
    tmp_dir: dir
  } do
    core = __MODULE__.Core
    start_supervised!({Helyx.Core, name: core, plugins: CodingAgent.plugins()})
    path = Path.join(dir, "review")

    call = %Helyx.Message.ToolCall{
      id: "a",
      name: "write",
      arguments: %{"path" => path, "content" => "approved"}
    }

    :ok = Helyx.Provider.Fake.script(core, "gate", [[call], ["done"]])

    {:ok, session} =
      Session.start(core, model: "fake/gate", permission_mode: :supervised, cwd: dir)

    {:ok, _, _} = Session.subscribe(session, answers: true)
    :ok = Session.prompt(session, "go")
    events = collect_until(:ask)

    assert Enum.any?(events, fn
             %{type: :message_end, turn_id: id, data: %{message: %{role: :user, id: id}}}
             when is_binary(id) ->
               true

             _ ->
               false
           end)

    [ask] = of_type(events, :ask)
    assert ask.request["kind"] == "approval"
    refute File.exists?(path)
    assert :ok = Session.answer(session, ask.ask_id, %{"decision" => "allow"})
    collect_until(:turn_end)
    assert File.read!(path) == "approved"
  end

  test "a supervised screenshot requires approval before contacting the device" do
    core = __MODULE__.Core
    start_supervised!({Helyx.Core, name: core, plugins: CodingAgent.plugins(device_nodes: true)})

    call = %Helyx.Message.ToolCall{
      id: "shot",
      name: "device_screenshot",
      arguments: %{"node_id" => "node", "device_id" => "phone"}
    }

    :ok = Helyx.Provider.Fake.script(core, "camera", [[call], ["done"]])
    {:ok, session} = Session.start(core, model: "fake/camera", permission_mode: :supervised)
    {:ok, _, _} = Session.subscribe(session, answers: true)
    :ok = Session.prompt(session, "go")
    [ask] = collect_until(:ask) |> of_type(:ask)
    assert ask.request["kind"] == "approval"
    :ok = Session.answer(session, ask.ask_id, %{"decision" => "deny"})
    collect_until(:turn_end)
  end

  @tag :tmp_dir
  test "request_secret goes straight to its secret prompt without a duplicate approval ask", %{
    tmp_dir: dir
  } do
    core = __MODULE__.Core
    start_supervised!({Helyx.Core, name: core, plugins: CodingAgent.plugins()})

    call = %Helyx.Message.ToolCall{
      id: "s1",
      name: "request_secret",
      arguments: %{"label" => "API key"}
    }

    :ok = Helyx.Provider.Fake.script(core, "secret-gate", [[call], ["done"]])

    {:ok, session} =
      Session.start(core, model: "fake/secret-gate", permission_mode: :supervised, cwd: dir)

    {:ok, _, _} = Session.subscribe(session, answers: true)
    :ok = Session.prompt(session, "go")
    [ask] = collect_until(:ask) |> of_type(:ask)
    assert ask.request["kind"] == "secret"
    assert :ok = Session.answer(session, ask.ask_id, %{"cancelled" => true})
    collect_until(:turn_end)
  end

  test "render_html requires approval when supervised" do
    core = __MODULE__.Core
    start_supervised!({Helyx.Core, name: core, plugins: CodingAgent.plugins()})

    call = %Helyx.Message.ToolCall{
      id: "html1",
      name: "render_html",
      arguments: %{"title" => "Chart", "html" => "<p>hi</p>"}
    }

    :ok = Helyx.Provider.Fake.script(core, "html-gate", [[call], ["done"]])
    {:ok, session} = Session.start(core, model: "fake/html-gate", permission_mode: :supervised)
    {:ok, _, _} = Session.subscribe(session, answers: true)
    :ok = Session.prompt(session, "go")
    [ask] = collect_until(:ask) |> of_type(:ask)
    assert ask.request["kind"] == "approval"
    assert :ok = Session.answer(session, ask.ask_id, %{"decision" => "deny"})
    collect_until(:turn_end)
  end
end
