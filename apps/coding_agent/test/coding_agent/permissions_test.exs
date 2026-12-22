defmodule CodingAgent.PermissionsTest do
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]

  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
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
      call = %ToolCall{id: "c", name: "read", arguments: %{}}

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
    core = start_core([Native | CodingAgent.plugins()])
    {session, events} = start_and_prompt(core, "native/test")
    [ask] = of_type(events, :ask)
    refute_received {:decision, _}
    :ok = Session.answer(session, ask.ask_id, %{"decision" => "deny"})
    assert_receive {:decision, {:deny, _}}
  end

  @tag :tmp_dir
  test "the coding agent waits for approval before writing on its first supervised turn", %{
    tmp_dir: dir
  } do
    core = start_core(CodingAgent.plugins())
    path = Path.join(dir, "review")
    args = %{"path" => path, "content" => "approved"}
    call = %ToolCall{id: "a", name: "write", arguments: args}
    :ok = Fake.script(core, "gate", [[call], ["done"]])
    {session, events} = start_and_prompt(core, "fake/gate", cwd: dir)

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

  @tag :tmp_dir
  test "supervised tool ask kinds: approval-gated tools vs request_secret", %{tmp_dir: dir} do
    core = start_core(CodingAgent.plugins(device_nodes: true))
    deny = %{"decision" => "deny"}

    cases = [
      {"device_screenshot", %{"node_id" => "node", "device_id" => "phone"}, "approval", deny},
      {"render_html", %{"title" => "Chart", "html" => "<p>hi</p>"}, "approval", deny},
      {"request_secret", %{"label" => "API key"}, "secret", %{"cancelled" => true}}
    ]

    for {tool, args, kind, answer} <- cases do
      call = %ToolCall{id: tool, name: tool, arguments: args}
      :ok = Fake.script(core, tool, [[call], ["done"]])
      {session, events} = start_and_prompt(core, "fake/#{tool}", cwd: dir)
      [ask] = of_type(events, :ask)
      assert ask.request["kind"] == kind, tool
      assert :ok = Session.answer(session, ask.ask_id, answer)
      collect_until(:turn_end)
    end
  end

  defp start_core(plugins) do
    core = __MODULE__.Core
    start_supervised!({Helyx.Core, name: core, plugins: plugins})
    core
  end

  defp start_and_prompt(core, model, opts \\ []) do
    {:ok, session} = Session.start(core, [model: model, permission_mode: :supervised] ++ opts)
    {:ok, _, _} = Session.subscribe(session, answers: true)
    :ok = Session.prompt(session, "go")
    {session, collect_until(:ask)}
  end
end
