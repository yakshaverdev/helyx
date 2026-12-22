defmodule Helyx.Tool.ScheduleTest do
  # Schedule tools over a Hub (`docs/features/coordinator.md`). Not async: reads app env.
  use ExUnit.Case, async: false

  import Helyx.Test.Events, only: [collect_until: 1]

  alias Helyx.{Event, Hub, Message, Session, Sessions}
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Test.HubWake

  @moduletag :tmp_dir

  @missing "AAAAAAAAAAAA"
  @tools [Helyx.Tool.Schedule, Helyx.Tool.ScheduleList, Helyx.Tool.ScheduleDelete]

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

  # Runs calls in one Hub coordinator session inside a Task to isolate its event mailbox.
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

  defp coordinate_errors(ctx, user, cases) do
    results = coordinate(ctx, user, Enum.map(cases, &elem(&1, 0)))
    assert length(results) == length(cases)

    for {res, {_call, expected}} <- Enum.zip(results, cases) do
      assert res.is_error == true
      assert Message.text(res) =~ expected
      Message.text(res)
    end
  end

  defp call(name, args),
    do: %ToolCall{id: "c#{System.unique_integer([:positive])}", name: name, arguments: args}

  defp ok_text(%Message{is_error: false} = msg), do: Message.text(msg)

  defp target(ctx, user) do
    {:ok, session} =
      Hub.start_session(ctx.hub, user,
        model: "fake/echo",
        cwd: ctx.dir,
        permission_mode: :supervised
      )

    session
  end

  defp schedule!(ctx, user, session, prompt) do
    params = %{"session" => session.id, "at" => System.os_time(:second) + 600, "prompt" => prompt}
    {:ok, schedule} = Hub.schedule(ctx.hub, user, params)
    schedule
  end

  test "schedule_list and schedule_delete enforce isolation, CRUD, and bad arguments", ctx do
    session = target(ctx, ctx.ann)
    at = System.os_time(:second) + 600

    [empty, created, all, one] =
      coordinate(ctx, ctx.ann, [
        call("schedule_list", %{}),
        call("schedule", %{"id" => session.id, "at" => at, "prompt" => "wake"}),
        call("schedule_list", %{}),
        call("schedule_list", %{"id" => session.id})
      ])

    assert ok_text(empty) == "no schedules"
    [_, id] = Regex.run(~r/^schedule (\S+):/, ok_text(created))
    all_text = ok_text(all)
    assert all_text =~ "schedule #{id}: session #{session.id}"
    assert all_text =~ "once"
    assert all_text =~ "prompt \"wake\""
    assert ok_text(one) == all_text

    # Another user gets the same error as a missing id on both list and delete.
    [other_list, missing_list, other_del, missing_del] =
      coordinate_errors(ctx, ctx.bob, [
        {call("schedule_list", %{"id" => session.id}), "no such session runs"},
        {call("schedule_list", %{"id" => @missing}), "no such session runs"},
        {call("schedule_delete", %{"schedule" => id}), "no such schedule"},
        {call("schedule_delete", %{"schedule" => @missing}), "no such schedule"}
      ])

    assert other_list == missing_list
    assert other_del == missing_del

    # Owner deletes the schedule; bad argument shapes fail with explicit errors.
    [deleted, after_del] =
      coordinate(ctx, ctx.ann, [
        call("schedule_delete", %{"schedule" => id}),
        call("schedule_list", %{})
      ])

    assert ok_text(deleted) == "deleted schedule #{id}"
    assert ok_text(after_del) == "no schedules"

    coordinate_errors(ctx, ctx.ann, [
      {call("schedule_delete", %{"schedule" => ""}), "the id must be a schedule id"},
      {call("schedule_list", %{"id" => ""}), "the id must be a session id"},
      {call("schedule_list", %{"other" => 1}), "it takes only the optional id of a session"}
    ])
  end

  test "schedule_list escapes control bytes, cuts prompts at 256 bytes, and shows last outcome",
       ctx do
    session = target(ctx, ctx.ann)

    # Control byte, 300-byte cut, exact 256-byte UTF-8 boundary, and mid-char cut (257 bytes).
    prompts = [
      "deploy\x01 the build",
      String.duplicate("a", 300),
      String.duplicate("b", 254) <> "é",
      String.duplicate("c", 255) <> "é"
    ]

    at = System.os_time(:second) + 600

    create_calls =
      for prompt <- prompts do
        call("schedule", %{"id" => session.id, "at" => at, "prompt" => prompt})
      end

    created = coordinate(ctx, ctx.ann, create_calls)
    assert length(created) == length(prompts)
    Enum.each(created, &assert(ok_text(&1) =~ "schedule "))

    due_id = HubWake.due(ctx, ctx.ann, session.id)
    HubWake.poll(ctx.hub)
    row = HubWake.wait_row(ctx.hub, due_id, &(&1.last_outcome == "delivered"))

    [list] = coordinate(ctx, ctx.ann, [call("schedule_list", %{})])
    text = ok_text(list)
    assert text =~ ~S(prompt "deploy\x01 the build")
    assert text =~ "prompt \"" <> String.duplicate("a", 256) <> "\" (cut, 300 bytes)"
    refute text =~ String.duplicate("a", 257)
    assert text =~ ~r/prompt "b{254}é"$/mu
    assert text =~ "prompt \"" <> String.duplicate("c", 255) <> "\" (cut, 257 bytes)"
    assert text =~ "schedule #{due_id}: "
    assert text =~ "ended, last run delivered at #{row.last_at}, "
  end

  test "schedule_list stays under the result bound at the cap of a user", ctx do
    # 16 sessions x 16 schedules with control bytes that `inspect` expands 4x.
    prompt = String.duplicate("\x01", 300)

    for _ <- 1..16 do
      session = target(ctx, ctx.ann)
      for _ <- 1..16, do: schedule!(ctx, ctx.ann, session, prompt)
    end

    [list] = coordinate(ctx, ctx.ann, [call("schedule_list", %{})])
    text = ok_text(list)
    assert byte_size(text) <= Message.max_result_bytes()
    assert text =~ "prompt \"" <> String.duplicate("\\x01", 256) <> "\""
    [_, shown, rest] = Regex.run(~r/\A(.*)\n(\d+) more not shown/s, text)
    assert length(String.split(shown, "\n")) + String.to_integer(rest) == 256
  end

  test "schedule tool inherits the turn's granting token even when another token or owner started the session",
       ctx do
    {:ok, token_a} = Hub.create_token(ctx.hub, ctx.ann, "bot-a")
    token_a_id = hd(String.split(token_a, "."))
    {:ok, token_b} = Hub.create_token(ctx.hub, ctx.ann, "bot-b")
    token_b_id = hd(String.split(token_b, "."))
    target_session = target(ctx, ctx.ann)

    model = "tok_coord_#{System.unique_integer([:positive])}"

    sched_call =
      call("schedule", %{
        "id" => target_session.id,
        "at" => System.os_time(:second) + 600,
        "prompt" => "from token b"
      })

    :ok = Fake.script(ctx.core, model, [[sched_call], ["Done."]])

    {:ok, session} =
      Hub.start_session(ctx.hub, ctx.ann,
        model: "fake/#{model}",
        cwd: ctx.dir,
        token: token_a_id
      )

    :ok = Hub.revoke_token(ctx.hub, token_a_id)
    {:ok, _, _} = Session.subscribe(session)
    :ok = Session.prompt(session, "go", grant: token_b_id)

    [created] =
      for %Event{type: :tool_execution_end, data: %{message: m}} <- collect_until(:turn_end),
          do: m

    [_, id] = Regex.run(~r/^schedule (\S+):/, ok_text(created))
    assert HubWake.row(ctx.hub, id).token_id == token_b_id

    :ok = Hub.revoke_token(ctx.hub, token_b_id)
    past = System.os_time(:second) - 1
    HubWake.set(ctx.hub, id, at: past, due_at: past, next_try_at: past)
    HubWake.poll(ctx.hub)

    assert %{last_outcome: "refused"} =
             HubWake.wait_row(ctx.hub, id, &(&1.last_outcome != nil))
  end
end
