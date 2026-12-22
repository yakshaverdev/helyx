defmodule Helyx.Hub.Schedules do
  @moduledoc false

  alias Helyx.Hub.Rules

  @per_session 16
  @per_user 256
  @tz_db Tz.TimeZoneDatabase
  @max_timezone_bytes 64

  def handle({:schedule_create, auth, session_id, exists?, fields}, deadline, state) do
    %{store: mod, db: db} = state

    with :ok <- Rules.credential(auth, state),
         {:ok, access} <- Rules.access(session_id, exists?, state),
         :ok <- Rules.allowed(:write, access, auth.user) do
      row = %{
        id: new_id(),
        owner: auth.user,
        session_id: session_id,
        prompt: fields.prompt,
        at: fields.at,
        every: fields.every,
        timezone: fields[:timezone],
        local_time: fields[:local_time],
        weekdays: fields[:weekdays],
        run: 0,
        delivery_id: new_id(),
        due_at: fields.at,
        next_try_at: fields.at,
        last_at: nil,
        last_outcome: nil,
        created_at: System.os_time(:second),
        subscription_id: nil,
        token_id: auth.token || ""
      }

      with :ok <- mod.put_schedule(db, row, @per_session, @per_user, deadline), do: {:ok, row}
    end
  end

  def handle({:schedule_list, auth, nil, _exists?}, _deadline, %{store: mod, db: db} = state) do
    with :ok <- Rules.credential(auth, state), do: mod.schedules(db, auth.user, nil)
  end

  def handle({:schedule_list, auth, session_id, exists?}, _deadline, state) do
    %{store: mod, db: db} = state

    with :ok <- Rules.credential(auth, state),
         {:ok, access} <- Rules.access(session_id, exists?, state),
         :ok <- Rules.allowed(:read, access, auth.user),
         do: mod.schedules(db, auth.user, session_id)
  end

  def handle({:schedule_delete, auth, id}, deadline, %{store: mod, db: db} = state) do
    with :ok <- Rules.credential(auth, state) do
      case mod.delete_schedule(db, auth.user, id, deadline) do
        {:error, :not_found} -> {:error, :unknown_schedule}
        other -> other
      end
    end
  end

  def view(row) do
    %{
      id: row.id,
      session: row.session_id,
      at: row.at,
      every: row.every,
      timezone: row.timezone,
      local_time: row.local_time,
      weekdays: row.weekdays,
      prompt: row.prompt,
      pending: row.delivery_id != nil,
      last_at: row.last_at,
      last_outcome: row.last_outcome
    }
  end

  @doc """
  The rule of a local wall-clock schedule: an IANA `timezone`, a
  `local_time` `"HH:MM"`, and the ISO `weekdays` (1 is Monday, 7 is Sunday),
  or nil for every day.
  """
  def rule(row), do: Map.take(row, [:timezone, :local_time, :weekdays])

  @doc "The time zone database of the local schedules."
  def tz_db, do: @tz_db

  @doc "Tells if `name` is an IANA time zone name that the database knows."
  def timezone?(name) when is_binary(name) and byte_size(name) in 1..@max_timezone_bytes,
    do: match?({:ok, _now}, DateTime.now(name, @tz_db))

  def timezone?(_name), do: false

  @doc """
  The next run of `rule` strictly after `from_unix`, in POSIX seconds: the
  first day on or after the local date of `from_unix` in the zone of the
  rule, of one of its weekdays, whose local time is later.

  A local time in a spring-forward gap runs at the first instant after the
  gap. A local time that occurs twice at a fall-back runs once, at the first
  of the two.
  """
  def next_local_run(from_unix, rule, tz_db) do
    time = Time.from_iso8601!(rule.local_time <> ":00")
    {:ok, from} = from_unix |> DateTime.from_unix!() |> DateTime.shift_zone(rule.timezone, tz_db)

    from
    |> DateTime.to_date()
    |> Stream.iterate(&Date.add(&1, 1))
    |> Stream.take(8)
    |> Stream.filter(&day?(&1, rule.weekdays))
    |> Stream.map(&(&1 |> NaiveDateTime.new!(time) |> local(rule.timezone, tz_db)))
    |> Enum.find(&(&1 > from_unix))
  end

  defp day?(_date, nil), do: true
  defp day?(date, weekdays), do: Date.day_of_week(date) in weekdays

  defp local(naive, timezone, tz_db) do
    case DateTime.from_naive(naive, timezone, tz_db) do
      {:ok, at} -> DateTime.to_unix(at)
      {:ambiguous, first, _second} -> DateTime.to_unix(first)
      {:gap, _just_before, just_after} -> DateTime.to_unix(just_after)
    end
  end

  def new_id, do: Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
end
