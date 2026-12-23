defmodule Helyx.Tool.SubscriptionTest do
  # Subscription tools over a Hub (`docs/features/coordinator.md`). Not async: reads app env.
  use ExUnit.Case, async: false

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
    core_opts = [name: core, plugins: [Fake | @tools], sessions_dir: data]
    start_supervised!({Helyx.Core, core_opts}, id: :core)
    hub_spec = Supervisor.child_spec({Hub, core: core, default_owner: "owner"}, id: :hub)
    hub = start_supervised!(hub_spec)
    {:ok, %{id: ann}} = Hub.add_user(hub, "ann")
    {:ok, %{id: bob}} = Hub.add_user(hub, "bob")

    Application.put_env(:helyx_plugins, :coordinator_hubs, %{core => hub})
    modes = %{"echo" => [model: "fake/echo", tools: []]}
    Application.put_env(:helyx_plugins, :coordinator_modes, modes)

    on_exit(fn ->
      Application.delete_env(:helyx_plugins, :coordinator_hubs)
      Application.delete_env(:helyx_plugins, :coordinator_modes)
    end)

    %{core: core, hub: hub, ann: ann, bob: bob, dir: dir}
  end

  defp call(name, args),
    do: %ToolCall{id: "c#{System.unique_integer([:positive])}", name: name, arguments: args}

  defp ok_text(%Message{is_error: false} = msg), do: Message.text(msg)

  defp coordinate(ctx, user, calls) do
    model = "coord_#{System.unique_integer([:positive])}"
    :ok = Fake.script(ctx.core, model, Enum.map(calls, &[&1]) ++ [["Done."]])
    {:ok, session} = Hub.start_session(ctx.hub, user, model: "fake/#{model}", cwd: ctx.dir)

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

  defp start_session(ctx, user) do
    {:ok, session} = Hub.start_session(ctx.hub, user, model: "fake/echo", cwd: ctx.dir)
    session
  end

  defp subscribe!(ctx, user, session, prompt, extra \\ %{}) do
    params = Map.merge(%{"session" => session.id, "prompt" => prompt}, extra)
    {:ok, %{subscription: sub, secret: secret}} = Hub.subscribe(ctx.hub, user, params)
    {sub, secret}
  end

  test "subscription_list and subscription_delete enforce isolation, formatting, and CRUD", ctx do
    ann_session = start_session(ctx, ctx.ann)
    ann_other = start_session(ctx, ctx.ann)
    label = %{"label" => "hook"}
    {sub, secret} = subscribe!(ctx, ctx.ann, ann_session, "event: {{payload}}", label)
    cut_tpl = "line\n\"q\" " <> String.duplicate("p", 300) <> "{{payload}}"
    {cut_sub, cut_secret} = subscribe!(ctx, ctx.ann, ann_other, cut_tpl)

    # Another user sees none of ann's subscriptions.
    [bob_empty] = coordinate(ctx, ctx.bob, [call("subscription_list", %{})])
    assert ok_text(bob_empty) == "no event subscriptions"

    {bob_sub, _} = subscribe!(ctx, ctx.bob, start_session(ctx, ctx.bob), "event: {{payload}}")

    [all, one, other_del, del_sub, del_cut] =
      coordinate(ctx, ctx.ann, [
        call("subscription_list", %{}),
        call("subscription_list", %{"id" => sub.session}),
        call("subscription_delete", %{"id" => bob_sub.id}),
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

    # Cross-user delete is denied; owner's deletes succeed while bob's survives.
    assert %Message{is_error: true} = other_del
    assert Message.text(other_del) =~ "no such event subscription"
    assert ok_text(del_sub) == "subscription #{sub.id} deleted"
    assert ok_text(del_cut) == "subscription #{cut_sub.id} deleted"
    assert {:ok, []} = Hub.subscriptions(ctx.hub, ctx.ann, nil)
    assert {:ok, [%{id: bob_id}]} = Hub.subscriptions(ctx.hub, ctx.bob, nil)
    assert bob_id == bob_sub.id
  end

  test "subscription_list stays under the result bound at the 256-subscription cap", ctx do
    template = String.duplicate("p", @max_template - 11) <> "{{payload}}"

    for _ <- 1..16 do
      session = start_session(ctx, ctx.ann)
      for _ <- 1..16, do: subscribe!(ctx, ctx.ann, session, template)
    end

    [result] = coordinate(ctx, ctx.ann, [call("subscription_list", %{})])
    text = ok_text(result)
    assert byte_size(text) < 60_100
    assert text =~ ~r/\n\d+ more not shown; list the subscriptions of one session/
    assert text =~ "(cut, 16384 bytes)"
  end
end
