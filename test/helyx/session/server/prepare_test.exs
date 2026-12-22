defmodule Helyx.Session.Server.PrepareTest do
  # The `:deadline` option of the prepare Task (#835): the ModelContext and
  # the Compaction plugin read the monotonic time in ms of its kill
  # (docs/features/session-lifecycle.md).
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1]
  import Helyx.Test.SessionCase, only: [final_text: 1, start_core: 1]

  alias Helyx.Session
  alias Helyx.Session.Server.State

  # The budget of the prepare Task in the margin check, and the time that the
  # build leaves before the deadline: the margin for load of the steps after
  # the build, the compaction and the reply.
  @prepare_ms 600
  @load_margin_ms 300

  defmodule DeadlineContext do
    @moduledoc false
    # Sends its `:deadline` and the time of the read to the process registered
    # as `:"deadline_#{core}"`. A last message "until <ms>" waits until `ms`
    # before the deadline, then returns.
    @behaviour Helyx.ModelContext

    @impl true
    def build(context, opts) do
      now = System.monotonic_time(:millisecond)
      send(:"deadline_#{opts[:core]}", {:build, opts[:deadline], now})

      case Helyx.Message.text(List.last(context.messages)) do
        "until " <> margin ->
          Process.sleep(max(opts[:deadline] - String.to_integer(margin) - now, 0))

        _other ->
          :ok
      end

      %{context | system: "built"}
    end
  end

  defmodule DeadlineCompaction do
    @moduledoc false
    # Sends its `:deadline` as `DeadlineContext` does, and keeps the context.
    @behaviour Helyx.Compaction

    @impl true
    def compact(context, opts) do
      send(:"deadline_#{opts[:core]}", {:compact, opts[:deadline]})
      context
    end
  end

  defp prompt_deadline(session, text) do
    before = System.monotonic_time(:millisecond)
    :ok = Session.prompt(session, text)
    assert_receive {:build, deadline, read}
    assert_receive {:compact, ^deadline}
    assert final_text(collect_until(:turn_end)) == "built"
    {before, deadline, read}
  end

  test "prepare Task shares deadline across plugins, refreshes per turn, and respects margin" do
    core = start_core([Helyx.Test.Provider, DeadlineContext, DeadlineCompaction])
    Process.register(self(), :"deadline_#{core}")
    {:ok, session} = Session.start(core, model: "test/system")
    {:ok, _, ref} = Session.subscribe(session)

    # The moduledocs of the two interfaces name this budget.
    budget = State.prepare_ms()
    assert budget == 10_000

    # The Task starts after `before` and before the read in the build: an order
    # of two instants, which load cannot break.
    {before, deadline, read} = prompt_deadline(session, "one")
    assert is_integer(deadline)
    assert deadline >= before + budget
    assert deadline <= read + budget

    # The next prepare Task has its own deadline.
    {before, next, _read} = prompt_deadline(session, "two")
    assert next >= before + budget

    # A build returning before its deadline less a margin still succeeds.
    :sys.replace_state(Session.pid(session), &put_in(&1.deadline_ms.prepare, @prepare_ms))
    {_before, deadline, _read} = prompt_deadline(session, "until #{@load_margin_ms}")
    assert System.monotonic_time(:millisecond) >= deadline - @load_margin_ms
    Process.demonitor(ref, [:flush])
  end
end
