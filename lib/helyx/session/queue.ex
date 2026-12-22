defmodule Helyx.Session.Queue.Ends do
  @moduledoc false
  defstruct items: [], running: 0, wake: :on, steer: :open, runs: %{}, revoked: MapSet.new()

  @type t :: %__MODULE__{
          items: [Helyx.Message.t()],
          running: non_neg_integer(),
          wake: :on | :off,
          steer: :open | :closed,
          runs: %{String.t() => {Helyx.Session.Limits.t() | nil, MapSet.t(String.t())}},
          revoked: MapSet.t(String.t())
        }
end

defmodule Helyx.Session.Queue.Sent do
  @moduledoc false
  defstruct [:from, :id, :item, status: :pending]

  @type t :: %__MODULE__{
          from: reference(),
          id: String.t(),
          item: {:steer, Helyx.Message.t()} | {:end, Helyx.Message.t()},
          status: :pending | {:ended, String.t()} | :accepted | :taken | :resolved | :revoked
        }
end

defmodule Helyx.Session.Queue do
  @moduledoc false
  # Per-session queue for steers, follow-ups, sent-steer ledger, background ends, and hook continues.

  alias __MODULE__.{Ends, Sent}
  alias Helyx.Session.Limits

  @limit 32

  defstruct steers: [],
            follow_ups: [],
            sent: [],
            ends: %Ends{},
            continue: nil,
            hook_turns: 0,
            limits: %{},
            grants: %{}

  @type item :: Helyx.Message.t()
  @type text :: item() | {:end, item()}
  @type t :: %__MODULE__{
          steers: [item()],
          follow_ups: [item()],
          sent: [Sent.t()],
          ends: Ends.t(),
          continue: item() | nil,
          hook_turns: non_neg_integer(),
          limits: %{String.t() => Limits.t()},
          grants: %{String.t() => MapSet.t(String.t())}
        }
  @type effect ::
          {:take, text()} | {:notice, String.t(), item()} | {:dropped, [item()]} | :abort_revoked

  @spec push(t(), :steers | :follow_ups, item(), Limits.t() | nil, MapSet.t(String.t())) ::
          {:ok, t()} | {:error, :queue_full}
  def push(queue, key, text, limits \\ nil, grants \\ MapSet.new())

  def push(%__MODULE__{} = queue, :steers, text, limits, grants) do
    if room?(queue),
      do: {:ok, put_work(%{queue | steers: queue.steers ++ [text]}, text, limits, grants)},
      else: {:error, :queue_full}
  end

  def push(%__MODULE__{follow_ups: follow_ups} = queue, :follow_ups, text, limits, grants) do
    if length(follow_ups) < @limit,
      do: {:ok, put_work(%{queue | follow_ups: follow_ups ++ [text]}, text, limits, grants)},
      else: {:error, :queue_full}
  end

  @spec put_work(t(), item(), Limits.t() | nil, MapSet.t(String.t())) :: t()
  def put_work(%__MODULE__{} = queue, text, limits, grants) do
    queue |> put_limit(text, limits) |> put_grants(text, grants)
  end

  @spec put_limit(t(), item(), Limits.t() | nil) :: t()
  def put_limit(%__MODULE__{} = queue, _text, nil), do: queue

  def put_limit(%__MODULE__{limits: limits} = queue, %Helyx.Message{id: id}, %Limits{} = req)
      when is_binary(id),
      do: %{queue | limits: Map.put(limits, id, req)}

  def put_limit(%__MODULE__{} = queue, _text, _req), do: queue

  defp put_grants(%__MODULE__{grants: map} = queue, %Helyx.Message{id: id}, %MapSet{} = grants)
       when is_binary(id) do
    if MapSet.size(grants) == 0,
      do: queue,
      else: %{queue | grants: Map.put(map, id, grants)}
  end

  defp put_grants(%__MODULE__{} = queue, _text, _grants), do: queue

  @spec limit_for(t(), item()) :: Limits.t() | nil
  def limit_for(%__MODULE__{limits: limits}, %Helyx.Message{id: id}) when is_binary(id),
    do: Map.get(limits, id)

  def limit_for(%__MODULE__{}, _item), do: nil

  @spec grants_for(t(), item()) :: MapSet.t(String.t())
  def grants_for(%__MODULE__{grants: map}, %Helyx.Message{id: id}) when is_binary(id),
    do: Map.get(map, id, MapSet.new())

  def grants_for(%__MODULE__{}, _item), do: MapSet.new()

  @spec drop_limits(t(), [item()]) :: t()
  def drop_limits(%__MODULE__{limits: limits, grants: grants} = queue, _items)
      when map_size(limits) == 0 and map_size(grants) == 0,
      do: queue

  def drop_limits(%__MODULE__{limits: limits, grants: grants} = queue, items) do
    ids = for %Helyx.Message{id: id} <- items, is_binary(id), do: id
    %{queue | limits: Map.drop(limits, ids), grants: Map.drop(grants, ids)}
  end

  @spec revoke_grants(t(), MapSet.t(String.t())) ::
          {t(), [effect()], [String.t()], [String.t()]}
  def revoke_grants(%__MODULE__{} = queue, revoked) do
    if MapSet.size(revoked) == 0 do
      {queue, [], [], []}
    else
      do_revoke_grants(queue, revoked)
    end
  end

  defp do_revoke_grants(%__MODULE__{} = queue, revoked) do
    match? = &(not MapSet.disjoint?(grants_for(queue, &1), revoked))
    {drop_s, steers} = Enum.split_with(queue.steers, match?)
    {drop_f, follow_ups} = Enum.split_with(queue.follow_ups, match?)

    {drop_c, continue} =
      if queue.continue != nil and match?.(queue.continue),
        do: {[queue.continue], nil},
        else: {[], queue.continue}

    {drop_ends, kept_ends} = Enum.split_with(queue.ends.items, match?)
    {revoked_runs, kept_runs} = split_runs(queue.ends.runs, revoked)
    {queue, sent_notices, sent_dropped, sent_end_ids} = revoke_sent(queue, match?)

    dropped = drop_s ++ drop_f ++ drop_c
    effects = sent_notices ++ if(dropped == [], do: [], else: [{:dropped, dropped}])
    dropped_end_ids = Enum.uniq(end_ids(drop_ends) ++ sent_end_ids)

    ends = %{
      queue.ends
      | items: kept_ends,
        runs: kept_runs,
        running: max(queue.ends.running - length(revoked_runs), 0)
    }

    queue =
      %{queue | steers: steers, follow_ups: follow_ups, continue: continue, ends: ends}
      |> drop_limits(dropped ++ drop_ends ++ sent_dropped)

    {queue, effects, revoked_runs, dropped_end_ids}
  end

  @spec mark_revoked_ends(t(), [String.t()]) :: t()
  def mark_revoked_ends(%__MODULE__{} = queue, []), do: queue

  def mark_revoked_ends(%__MODULE__{ends: ends} = queue, in_flight),
    do: %{queue | ends: %{ends | revoked: MapSet.union(ends.revoked, MapSet.new(in_flight))}}

  defp split_runs(runs, revoked) do
    {gone, kept} =
      Map.split_with(runs, fn {_id, {_lim, grants}} -> not MapSet.disjoint?(grants, revoked) end)

    {Map.keys(gone), kept}
  end

  defp revoke_sent(%__MODULE__{sent: sent} = queue, match?) do
    {sent, {notices, dropped, end_ids}} =
      Enum.flat_map_reduce(sent, {[], [], []}, fn entry, acc ->
        revoke_sent_entry(entry, match?, acc)
      end)

    {%{queue | sent: sent}, Enum.reverse(notices), dropped, end_ids}
  end

  defp revoke_sent_entry(%Sent{status: status} = entry, _match?, acc)
       when status in [:taken, :resolved, :revoked],
       do: {[entry], acc}

  defp revoke_sent_entry(%Sent{item: item, status: status} = entry, match?, {ns, ds, eids}) do
    msg = plain(text(item))

    if match?.(msg),
      do: revoke_matched_entry(entry, status, item, msg, {ns, ds, eids}),
      else: {[entry], {ns, ds, eids}}
  end

  defp revoke_matched_entry(entry, status, item, msg, {ns, ds, eids}) do
    eids = maybe_add_end_id(item, eids)
    ds = [msg | ds]

    case status do
      :accepted ->
        {[], {ns, ds, eids}}

      :pending ->
        {[%{entry | status: :revoked}], {ns, ds, eids}}

      {:ended, turn_id} ->
        ns = if match?({:steer, _}, item), do: [{:notice, turn_id, msg} | ns], else: ns
        {[%{entry | status: :resolved}], {ns, ds, eids}}
    end
  end

  defp maybe_add_end_id({:end, %Helyx.Message{origin: %{kind: :background, id: id}}}, eids),
    do: [id | eids]

  defp maybe_add_end_id(_item, eids), do: eids

  defp end_ids(items),
    do: for(%Helyx.Message{origin: %{kind: :background, id: id}} <- items, do: id)

  @spec sent_grants(t()) :: MapSet.t(String.t())
  def sent_grants(%__MODULE__{sent: sent} = queue) do
    for %Sent{item: {_kind, item}} <- sent,
        grant <- grants_for(queue, item),
        into: MapSet.new(),
        do: grant
  end

  @spec sent_entry(t(), reference() | String.t(), :from | :id) :: item() | nil
  def sent_entry(%__MODULE__{sent: sent}, key, :from) do
    case Enum.find(sent, &(&1.from == key and &1.status == :pending)) do
      %Sent{item: item} -> plain(text(item))
      _ -> nil
    end
  end

  def sent_entry(%__MODULE__{sent: sent}, key, :id) do
    case Enum.find(sent, &(&1.id == key and &1.status in [:pending, :accepted])) do
      %Sent{item: item} -> plain(text(item))
      _ -> nil
    end
  end

  @spec room?(t()) :: boolean()
  def room?(%__MODULE__{steers: steers, sent: sent}),
    do: length(steers) + length(sent) < @limit

  @spec started(t(), String.t() | nil, Limits.t() | nil, MapSet.t(String.t())) :: t()
  def started(
        %__MODULE__{ends: ends} = queue,
        bg_id \\ nil,
        limits \\ nil,
        grants \\ MapSet.new()
      ) do
    runs = if is_binary(bg_id), do: Map.put(ends.runs, bg_id, {limits, grants}), else: ends.runs
    %{queue | ends: %{ends | running: ends.running + 1, runs: runs}}
  end

  @spec ended(t(), item()) :: t()
  def ended(%__MODULE__{ends: %Ends{} = ends} = queue, text) do
    bg_id = bg_id(text)

    cond do
      is_binary(bg_id) and MapSet.member?(ends.revoked, bg_id) ->
        %{queue | ends: %{ends | revoked: MapSet.delete(ends.revoked, bg_id)}}

      ends.running > 0 ->
        {work, runs} = if is_binary(bg_id), do: Map.pop(ends.runs, bg_id), else: {nil, ends.runs}
        ends = %{ends | running: ends.running - 1, runs: runs}
        queue = push_end(%{queue | ends: ends}, text)

        case work do
          {limits, grants} -> put_work(queue, text, limits, grants)
          nil -> queue
        end

      true ->
        raise FunctionClauseError, module: __MODULE__, function: :ended, arity: 2
    end
  end

  defp bg_id(%Helyx.Message{origin: %{kind: :background, id: id}}), do: id
  defp bg_id(_other), do: nil

  @spec revoked(t(), [String.t()]) :: t()
  def revoked(%__MODULE__{ends: %Ends{running: running} = ends} = queue, ids) do
    dropped_count = Enum.count(ids, &(not MapSet.member?(ends.revoked, &1)))
    runs = Map.drop(ends.runs, ids)
    revoked = MapSet.difference(ends.revoked, MapSet.new(ids))

    %{
      queue
      | ends: %{ends | running: max(running - dropped_count, 0), runs: runs, revoked: revoked}
    }
  end

  @spec put_ends(t(), [item()]) :: t()
  def put_ends(%__MODULE__{ends: ends} = queue, items),
    do: %{queue | ends: %{ends | items: items}}

  @spec push_end(t(), item()) :: t()
  def push_end(%__MODULE__{ends: ends} = queue, text),
    do: %{queue | ends: %{ends | items: ends.items ++ [text]}}

  @spec drain_ends(t()) :: {[item()], t()}
  def drain_ends(%__MODULE__{ends: ends} = queue),
    do: {ends.items, %{queue | ends: %{ends | items: []}}}

  @spec next_end(t()) :: {item(), t()} | nil
  def next_end(%__MODULE__{ends: %Ends{steer: :closed}}), do: nil

  def next_end(%__MODULE__{ends: %Ends{items: [text | rest]} = ends} = queue) do
    if room?(queue), do: {text, %{queue | ends: %{ends | items: rest}}}
  end

  def next_end(%__MODULE__{ends: %Ends{items: []}}), do: nil

  @spec wake?(t()) :: boolean()
  def wake?(%__MODULE__{ends: %Ends{items: items, wake: wake}}),
    do: items != [] and wake == :on

  @spec open(t()) :: t()
  def open(%__MODULE__{ends: ends} = queue),
    do: %{queue | ends: %{ends | wake: :on, steer: :open}}

  # Non-empty ends prevent idle stop so unconsumed ends are not rewritten as lost on resume.
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{steers: steers, follow_ups: follow_ups, sent: sent} = queue) do
    steers == [] and follow_ups == [] and sent == [] and
      queue.continue == nil and queue.ends.items == []
  end

  @spec counts(t()) :: %{
          steers: non_neg_integer(),
          follow_ups: non_neg_integer(),
          running: non_neg_integer(),
          held: non_neg_integer(),
          waiting: non_neg_integer()
        }
  def counts(%__MODULE__{ends: %Ends{items: items, running: running, wake: wake}} = queue) do
    {held, waiting} = if wake == :off, do: {length(items), 0}, else: {0, length(items)}

    sent =
      Enum.count(queue.sent, fn
        %Sent{item: {:end, _item}, status: status} when status not in [:taken, :resolved] -> true
        _other -> false
      end)

    %{
      steers: length(queue.steers),
      follow_ups: length(queue.follow_ups),
      running: running,
      held: held,
      waiting: waiting + sent
    }
  end

  @spec drain(t()) :: {[item()], t()}
  def drain(%__MODULE__{continue: %Helyx.Message{} = continue} = queue),
    do: {[continue], %{queue | continue: nil}}

  def drain(%__MODULE__{steers: [], follow_ups: [next | rest]} = queue),
    do: {[next], %{queue | follow_ups: rest}}

  def drain(%__MODULE__{} = queue), do: drain_steers(queue)

  @spec drain_steers(t()) :: {[item()], t()}
  def drain_steers(%__MODULE__{steers: steers} = queue), do: {steers, %{queue | steers: []}}

  @spec sent(t(), reference(), String.t(), text()) :: t()
  def sent(%__MODULE__{sent: sent} = queue, from, steer_id, {:end, item}),
    do: %{queue | sent: sent ++ [%Sent{from: from, id: steer_id, item: {:end, item}}]}

  def sent(%__MODULE__{sent: sent} = queue, from, steer_id, item),
    do: %{queue | sent: sent ++ [%Sent{from: from, id: steer_id, item: {:steer, item}}]}

  @spec take(t(), String.t()) :: {t(), [effect()]}
  def take(%__MODULE__{} = queue, steer_id) do
    case Enum.find(queue.sent, &(&1.id == steer_id)) do
      %Sent{from: from, status: :pending} = entry ->
        {drop_limits(put(queue, from, %{entry | status: :taken}), [plain(text(entry.item))]),
         [{:take, text(entry.item)}]}

      %Sent{from: from, status: :accepted} = entry ->
        {drop_limits(delete(queue, from), [plain(text(entry.item))]), [{:take, text(entry.item)}]}

      %Sent{from: from, status: :revoked} = entry ->
        {put(queue, from, %{entry | status: :resolved}), [:abort_revoked]}

      _unknown_or_ended ->
        {queue, []}
    end
  end

  @spec answer(t(), reference(), term(), boolean()) :: {t(), [effect()]}
  def answer(%__MODULE__{} = queue, from, reply, open?),
    do: answer_entry(queue, from, Enum.find(queue.sent, &(&1.from == from)), reply, open?)

  defp answer_entry(queue, from, %Sent{status: :revoked}, :rejected, _open?),
    do: {delete(queue, from), []}

  defp answer_entry(queue, from, %Sent{status: :revoked}, _reply, _open?),
    do: {delete(queue, from), [:abort_revoked]}

  defp answer_entry(queue, from, %Sent{status: status} = entry, :rejected, _open?)
       when status not in [:accepted, :taken, :resolved],
       do: {requeue(delete(queue, from), entry.item), []}

  defp answer_entry(queue, from, %Sent{status: :pending} = entry, _reply, _open?),
    do: {put(queue, from, %{entry | status: :accepted}), []}

  defp answer_entry(
         queue,
         from,
         %Sent{status: {:ended, _turn}, item: {:end, text}},
         _reply,
         open?
       ),
       do: {give_back(delete(queue, from), [text], open?), []}

  defp answer_entry(
         queue,
         from,
         %Sent{status: {:ended, turn}, item: {:steer, text}},
         _reply,
         _open?
       ),
       do: {drop_limits(delete(queue, from), [text]), [{:notice, turn, text}]}

  defp answer_entry(queue, from, %Sent{status: status, item: {:steer, msg}}, _reply, _open?)
       when status in [:taken, :resolved],
       do: {drop_limits(delete(queue, from), [msg]), []}

  defp answer_entry(queue, from, %Sent{status: status}, _reply, _open?)
       when status in [:taken, :resolved],
       do: {delete(queue, from), []}

  defp answer_entry(queue, _from, nil, _reply, _open?), do: {queue, []}

  @spec end_turn(t(), String.t(), boolean()) :: {t(), [effect()]}
  def end_turn(%__MODULE__{} = queue, turn_id, true) do
    map(return_ends(queue, :answered, false), fn
      %Sent{status: :accepted} = entry ->
        {[], [{:notice, turn_id, text(entry.item)}]}

      %Sent{status: :pending} = entry ->
        {[%{entry | status: {:ended, turn_id}}], []}

      %Sent{status: :revoked} = entry ->
        {[%{entry | status: :resolved}], []}

      entry ->
        {[entry], []}
    end)
    |> prune_noticed_limits()
  end

  def end_turn(%__MODULE__{} = queue, turn_id, false) do
    {queue, notices} = end_turn(return_ends(queue, :all, false), turn_id, true)
    {queue, more} = abort(queue)
    {queue, notices ++ more}
  end

  defp prune_noticed_limits({queue, effects}) do
    dropped = for {:notice, _turn, item} <- effects, do: plain(item)
    {drop_limits(queue, dropped), effects}
  end

  @spec abort(t()) :: {t(), [effect()]}
  def abort(%__MODULE__{} = queue) do
    {queue, notices} = settle(return_ends(queue, :all, false))
    dropped = queue.steers ++ queue.follow_ups
    effects = if dropped == [], do: notices, else: notices ++ [{:dropped, dropped}]
    noticed = for {:notice, _turn, item} <- notices, do: plain(item)
    cleared = dropped ++ noticed ++ List.wrap(queue.continue)

    {drop_limits(
       %{queue | steers: [], follow_ups: [], ends: %{queue.ends | wake: :off}, continue: nil},
       cleared
     ), effects}
  end

  @spec continue(t(), item(), Limits.t() | nil, MapSet.t(String.t())) :: t()
  def continue(%__MODULE__{} = queue, message, limits \\ nil, grants \\ MapSet.new()),
    do: put_work(%{queue | continue: message}, message, limits, grants)

  @spec count(t(), [item()]) :: t()
  def count(queue, []), do: queue

  def count(queue, [%Helyx.Message{origin: %{kind: :hook}}]),
    do: %{queue | hook_turns: queue.hook_turns + 1}

  def count(queue, _client), do: %{queue | hook_turns: 0}

  @spec provider_down(t(), boolean()) :: {t(), [effect()]}
  def provider_down(%__MODULE__{} = queue, open?) do
    {queue, effects} = settle(return_ends(queue, :all, open?))
    sent_steers = for %Sent{item: {:steer, item}} <- queue.sent, do: item
    {drop_limits(%{queue | sent: []}, sent_steers), effects}
  end

  defp return_ends(%__MODULE__{} = queue, which, open?) do
    {queue, texts} =
      map(queue, fn
        %Sent{status: :accepted, item: {:end, text}} ->
          {[], [text]}

        %Sent{status: status, item: {:end, text}} = entry
        when which == :all and (status == :pending or is_tuple(status)) ->
          {[%{entry | status: :resolved}], [text]}

        entry ->
          {[entry], []}
      end)

    give_back(queue, texts, open?)
  end

  # Returned ends hold (:wake :off) outside an open turn so repeated provider failures cannot loop.
  defp give_back(queue, [], _open?), do: queue

  defp give_back(%__MODULE__{ends: ends} = queue, texts, open?),
    do: %{
      queue
      | ends: %{ends | items: texts ++ ends.items, wake: if(open?, do: ends.wake, else: :off)}
    }

  # Keep settled entries as :resolved until their reply arrives so late replies are ignored.
  defp settle(queue) do
    map(queue, fn
      %Sent{status: {:ended, turn}} = entry ->
        {[%{entry | status: :resolved}], [{:notice, turn, text(entry.item)}]}

      entry ->
        {[entry], []}
    end)
  end

  defp put(%__MODULE__{sent: sent} = queue, from, %Sent{} = entry),
    do: %{queue | sent: Enum.map(sent, &if(&1.from == from, do: entry, else: &1))}

  defp requeue(%__MODULE__{ends: ends} = queue, {:end, text}),
    do: %{queue | ends: %{ends | items: ends.items ++ [text], steer: :closed}}

  defp requeue(%__MODULE__{steers: steers} = queue, {:steer, text}),
    do: %{queue | steers: steers ++ [text]}

  @spec plain(text()) :: item()
  def plain({:end, text}), do: text
  def plain(text), do: text

  defp text({:steer, item}), do: item
  defp text({:end, item}), do: {:end, item}

  defp delete(%__MODULE__{sent: sent} = queue, from),
    do: %{queue | sent: Enum.reject(sent, &(&1.from == from))}

  defp map(%__MODULE__{sent: sent} = queue, fun) do
    {sent, effects} =
      Enum.flat_map_reduce(sent, [], fn entry, effects ->
        {entries, new} = fun.(entry)
        {entries, effects ++ new}
      end)

    {%{queue | sent: sent}, effects}
  end
end
