defmodule Helyx.Tool.SubscriptionTest do
  # Subscription tools over a Hub (`docs/features/coordinator.md`).
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1]

  alias Helyx.{Event, Hub, Message, Session, Sessions}
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake

  @moduletag :tmp_dir

  @tools [Helyx.Tool.SubscriptionList, Helyx.Tool.SubscriptionDelete]
  @max_template 16_384

  setup %{tmp_dir: dir} do
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)
    core = :"core_#{System.unique_integer([:positive])}"
    hub_name = :"hub_#{System.unique_integer([:positive])}"

    plugin_config = %{
      coordinator_hubs: %{core => hub_name},
      coordinator_modes: %{"echo" => [model: "fake/echo", tools: []]}
    }

    core_opts = [
      name: core,
      plugins: [Fake | @tools],
      sessions_dir: data,
      plugin_config: plugin_config
    ]

    start_supervised!({Helyx.Core, core_opts}, id: :core)

    hub_spec = Supervisor.child_spec({Hub, name: hub_name, core: core}, id: :hub)
    hub = start_supervised!(hub_spec)

    %{core: core, hub: hub, dir: dir}
  end

  defp call(name, args),
    do: %ToolCall{id: "c#{System.unique_integer([:positive])}", name: name, arguments: args}

  defp ok_text(%Message{is_error: false} = msg), do: Message.text(msg)

  defp coordinate(ctx, calls) do
    model = "coord_#{System.unique_integer([:positive])}"
    :ok = Fake.script(ctx.core, model, Enum.map(calls, &[&1]) ++ [["Done."]])
    {:ok, session} = Hub.start_session(ctx.hub, model: "fake/#{model}", cwd: ctx.dir)

    task =
      Task.async(fn ->
        {:ok, _, _} = Session.subscribe(session)
        :ok = Session.prompt(session, "go")
        collect_until(:turn_end)
      end)

    events = Task.await(task, :infinity)
    :ok = Sessions.stop(session)
    for %Event{type: :tool_execution_end, data: %{message: m}} <- events, do: m
  end

  defp start_session(ctx) do
    {:ok, session} = Hub.start_session(ctx.hub, model: "fake/echo", cwd: ctx.dir)
    session
  end

  defp subscribe!(ctx, session, prompt, extra \\ %{}) do
    params = Map.merge(%{"session" => session.id, "prompt" => prompt}, extra)
    {:ok, %{subscription: sub, secret: secret}} = Hub.subscribe(ctx.hub, params)
    {sub, secret}
  end

  test "subscription_list and subscription_delete handle formatting, missing ids, and CRUD",
       ctx do
    [empty] = coordinate(ctx, [call("subscription_list", %{})])
    assert ok_text(empty) == "no event subscriptions"

    session1 = start_session(ctx)
    session2 = start_session(ctx)
    label = %{"label" => "hook"}
    {sub, secret} = subscribe!(ctx, session1, "event: {{payload}}", label)
    cut_tpl = "line\n\"q\" " <> String.duplicate("p", 300) <> "{{payload}}"
    {cut_sub, cut_secret} = subscribe!(ctx, session2, cut_tpl)

    [all, one, missing_del, del_sub, del_cut] =
      coordinate(ctx, [
        call("subscription_list", %{}),
        call("subscription_list", %{"id" => sub.session}),
        call("subscription_delete", %{"id" => "AAAAAAAAAAAA"}),
        call("subscription_delete", %{"id" => sub.id}),
        call("subscription_delete", %{"id" => cut_sub.id})
      ])

    # List shows metadata, escaped/cut templates, and never the webhook secret.
    text = ok_text(all)
    assert text =~ "subscription #{sub.id}"
    assert text =~ "session #{sub.session}"
    assert text =~ "label hook"
    assert text =~ "endpoint: /hooks/#{sub.id}"
    assert text =~ "event: {{payload}}"
    assert text =~ "(cut, #{byte_size(cut_tpl)} bytes)"
    assert text =~ ~S(line\n\"q\")
    one_text = ok_text(one)
    assert one_text =~ sub.id
    refute one_text =~ cut_sub.id

    for body <- [text, one_text], s <- [secret, cut_secret] do
      refute body =~ s
    end

    assert %Message{is_error: true} = missing_del
    assert Message.text(missing_del) =~ "no such event subscription"
    assert ok_text(del_sub) == "subscription #{sub.id} deleted"
    assert ok_text(del_cut) == "subscription #{cut_sub.id} deleted"
    assert {:ok, []} = Hub.subscriptions(ctx.hub, nil)
  end

  test "subscription_list stays under the result bound at the 256-subscription cap", ctx do
    template = String.duplicate("p", @max_template - 11) <> "{{payload}}"

    for _ <- 1..16 do
      session = start_session(ctx)
      for _ <- 1..16, do: subscribe!(ctx, session, template)
    end

    [result] = coordinate(ctx, [call("subscription_list", %{})])
    text = ok_text(result)
    assert byte_size(text) < 60_100
    assert text =~ ~r/\n\d+ more not shown; list the subscriptions of one session/
    assert text =~ "(cut, 16384 bytes)"
  end
end
