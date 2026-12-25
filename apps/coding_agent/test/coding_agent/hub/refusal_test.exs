defmodule CodingAgent.Hub.RefusalTest do
  # Every wire schema op is classified below so a new op fails until it has
  # missing-object coverage. Missing ids must answer cleanly without closing
  # the connection.
  use ExUnit.Case, async: true

  alias Helyx.Hub
  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir

  @doc_path Path.expand("../../../../../docs/features/wire-protocol.md", __DIR__)
  @server_token "the server token"
  @missing "AAAAAAAAAAAA"

  @no_object ~w(sessions.live providers.list commands.list sessions.saved start unsubscribe
                hub.projects.list worktrees.list worktrees.remove git.diff git.commit git.push
                sessions.search push.register push.unregister
                hub.projects.create pair.create pair.revoke pair.list
                records.subscribe records.unsubscribe)

  @bare_session_ops ~w(abort stop checkpoints.list resume hub.records.get hub.records.delete
                       hub.schedules.list hub.subscriptions.list)

  setup %{tmp_dir: dir} do
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake], sessions_dir: data}, id: :core)
    hub_opts = [core: core, server_token: fn -> @server_token end]
    hub = start_supervised!(Supervisor.child_spec({Hub, hub_opts}, id: :hub))

    transport =
      start_supervised!(
        {WebSocket,
         core: core, port: 0, authority: Hub.authority(hub), extensions: [CodingAgent.WireOps]}
      )

    %{hub: hub, port: WebSocket.port(transport)}
  end

  test "owner lists commands and checkpoints; missing session returns session_not_found",
       context do
    repo = Path.join(context.tmp_dir, "repo")
    File.mkdir_p!(repo)
    {_out, 0} = System.cmd("git", ["init", "--quiet", repo], stderr_to_stdout: true)
    owner = Client.open(context.port, @server_token)

    assert %{"ok" => true, "result" => %{"commands" => cmds}} =
             Client.request(owner, "0b", "commands.list", %{"cwd" => repo})

    assert is_list(cmds)

    start = %{"cwd" => repo, "model" => "fake/echo"}
    %{"result" => %{"session" => session}} = Client.request(owner, "1", "start", start)
    {:ok, _made} = Helyx.Checkpoint.capture(repo, session, "t1", hold: false)

    assert %{"result" => %{"checkpoints" => [%{"turn_id" => "t1"}]}} =
             Client.request(owner, "2", "checkpoints.list", %{"session" => session})

    assert %{"result" => %{"restored" => true}} =
             Client.request(owner, "3", "checkpoints.restore", %{
               "session" => session,
               "turn_id" => "t1"
             })

    for {op, params} <- [
          {"checkpoints.list", %{}},
          {"checkpoints.diff", %{"from" => "t1"}},
          {"checkpoints.restore", %{"turn_id" => "t1"}}
        ] do
      missing = Client.request(owner, "m", op, Map.put(params, "session", @missing))
      assert missing["error"]["code"] == "session_not_found", op
    end
  end

  test "every wire schema op is either no-object or covered by missing-object cases" do
    doc = File.read!(@doc_path)
    [_, rest] = String.split(doc, "<!-- wire-schema:start -->\n")
    [_, ops] = String.split(rest, "\nop = ")
    [ops | _] = String.split(ops, "\n\n")
    core_ops = for [_, op] <- Regex.scan(~r/"([a-z_.]+)"/, ops), into: MapSet.new(), do: op

    [_, ext_section] = String.split(doc, "### Optional extensions\n", parts: 2)
    [ext_block | _] = String.split(ext_section, "\nNotes on the codec:", parts: 2)

    ext_ops =
      for [_, op] <- Regex.scan(~r/^params\.([a-z_.]+)\s*=/m, ext_block),
          into: MapSet.new(),
          do: op

    schema = MapSet.union(core_ops, ext_ops)

    s_ops = MapSet.new(session_cases(), fn {op, _} -> op end)
    obj = object_cases("s")
    p_ops = MapSet.new(obj["project"], fn {op, _} -> op end)
    assert "hub.records.update" in s_ops and "hub.records.update" in p_ops

    covered =
      Enum.reduce(Map.values(obj), s_ops, &MapSet.union(&2, MapSet.new(&1, fn {op, _} -> op end)))

    no_object = MapSet.new(@no_object)
    assert MapSet.disjoint?(no_object, covered)
    assert MapSet.union(no_object, covered) == schema
  end

  test "missing ids answer with structured errors without closing the connection", context do
    owner = Client.open(context.port, @server_token)
    own = start(owner)

    for {op, params} <- session_cases() do
      got = request(owner, op, Map.put(params, session_key(op), @missing))
      assert %{"ok" => false, "error" => %{"code" => code, "text" => _}} = got
      refute code in ~w(failed timeout unknown_op), "#{op}: unexpected #{code}"
    end

    for {key, cases} <- object_cases(own), {op, params} <- cases do
      got = request(owner, op, Map.put(params, key, @missing))
      assert %{"ok" => false, "error" => %{"code" => code, "text" => _}} = got
      refute code in ~w(failed timeout unknown_op), "#{op}: unexpected #{code}"
    end
  end

  defp object_cases(own) do
    %{
      "project" => project_cases(own),
      "schedule" => bare_ops(["hub.schedules.delete"]),
      "subscription" => bare_ops(["hub.subscriptions.delete"])
    }
  end

  defp session_cases do
    over = String.duplicate("a", Helyx.Session.max_text_bytes() + 1)
    big_answer = %{"a" => String.duplicate("b", Helyx.Session.max_answer_bytes())}
    origin = &%{"kind" => "product", "id" => &1}
    schedule = schedule_params()
    subscription = subscription_params()

    variants = [
      %{"text" => "hi"},
      %{"text" => over},
      %{"text" => "hi", "origin" => origin.("")},
      %{"text" => "hi", "origin" => origin.(String.duplicate("o", 300))},
      %{"text" => 1},
      %{"text" => "hi", "actor" => %{"id" => "u1", "name" => "Ada"}},
      %{"text" => "hi", "actor" => %{"id" => ""}}
    ]

    text_cases = for op <- ~w(prompt steer follow_up), p <- variants, do: {op, p}

    grouped = [
      {"subscribe", [%{}, %{"tail" => 0}, %{"tail" => "1"}]},
      {"history", [%{"instance_id" => "x", "before" => "y"}, %{"instance_id" => "x"}]},
      {"set_model", [%{"model" => "fake/echo"}, %{"model" => "not a model ref"}, %{}]},
      {"set_mode", [%{"permission_mode" => "auto"}, %{"interaction_mode" => "spec"}]},
      {"compact", [%{}, %{"text" => over}]},
      {"answer",
       [
         %{"ask_id" => "a", "answer" => %{}},
         %{"ask_id" => "a", "answer" => big_answer},
         %{"ask_id" => "a"}
       ]},
      {"session.aside",
       [
         %{"text" => "why?"},
         %{"text" => String.duplicate("a", 65_537)},
         %{"text" => "why?", "model" => "not a model ref"},
         %{}
       ]},
      {"session.handoff", [%{}, %{"goal" => String.duplicate("a", 65_537)}, %{"goal" => 1}]},
      {"checkpoints.diff",
       [%{"from" => "t1"}, %{"from" => "refs/helyx/checkpoints/other/t1"}, %{}]},
      {"checkpoints.restore", [%{"turn_id" => "t1"}, %{}]},
      {"session.organize", [%{"action" => "pin"}, %{"action" => "nope"}, %{}]},
      {"hub.records.update",
       [%{"title" => "t"}, %{"title" => String.duplicate("t", 1_000)}, %{}]},
      {"hub.schedules.create",
       [
         schedule,
         %{schedule | "prompt" => String.duplicate("p", 16_385)},
         Map.put(schedule, "every", 1)
       ]},
      {"hub.subscriptions.create",
       [
         subscription,
         %{subscription | "prompt" => String.duplicate("p", 16_385)},
         Map.put(subscription, "prompt", "no placeholder")
       ]}
    ]

    bare_ops(@bare_session_ops) ++ text_cases ++ expand(grouped)
  end

  defp project_cases(own) do
    expand([
      {"hub.projects.update", [%{"name" => "n"}, %{"name" => ""}]},
      {"hub.projects.delete", [%{}, %{"x" => 1}]},
      {"hub.records.update", [%{"session" => own}, %{"session" => own, "title" => 7}]},
      {"hub.records.search", [%{}, %{"limit" => 0}]}
    ])
  end

  defp expand(groups), do: for({op, list} <- groups, params <- list, do: {op, params})
  defp bare_ops(ops), do: for(op <- ops, params <- [%{}, %{"x" => 1}], do: {op, params})

  defp schedule_params, do: %{"at" => System.os_time(:second) + 600, "prompt" => "hi"}
  defp subscription_params, do: %{"prompt" => "a payload: {{payload}}"}

  defp session_key("resume"), do: "id"
  defp session_key(_op), do: "session"

  defp request(socket, op, params) do
    json = JSON.encode!(%{"type" => "req", "id" => "r", "op" => op, "params" => params})
    :ok = Client.send_text(socket, json)
    Client.res(socket, "r")
  end

  defp start(socket) do
    start = %{"cwd" => File.cwd!(), "model" => "fake/echo"}
    %{"result" => %{"session" => id}} = Client.request(socket, "s", "start", start)
    id
  end
end
