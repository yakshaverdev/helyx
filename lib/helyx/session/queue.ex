defmodule Helyx.Session.Queue.Ends do
  @moduledoc false
  defstruct items: [], running: 0, wake: :on, steer: :open

  @type t :: %__MODULE__{
          items: [Helyx.Message.t()],
          running: non_neg_integer(),
          wake: :on | :off,
          steer: :open | :closed
        }
end

defmodule Helyx.Session.Queue.Sent do
  @moduledoc false
  defstruct [:from, :id, :item, status: :pending]

  @type t :: %__MODULE__{
          from: reference(),
          id: String.t(),
          item: {:steer, Helyx.Message.t()} | {:end, Helyx.Message.t()},
          status: :pending | {:ended, String.t()} | :accepted | :taken | :resolved
        }
end

defmodule Helyx.Session.Queue do
  @moduledoc false
  # Per-session queue for steers, follow-ups, sent-steer ledger, background ends, and hook continues.

  alias __MODULE__.{Ends, Sent}

  @limit 32

  defstruct steers: [],
            follow_ups: [],
            sent: [],
            ends: %Ends{},
            continue: nil,
            hook_turns: 0,
            at_most: %{}

  @type item :: Helyx.Message.t()
  @type text :: item() | {:end, item()}
  @type t :: %__MODULE__{
          steers: [item()],
          follow_ups: [item()],
          sent: [Sent.t()],
          ends: Ends.t(),
          continue: item() | nil,
          hook_turns: non_neg_integer(),
          at_most: %{String.t() => map()}
        }
  @type effect :: {:take, text()} | {:notice, String.t(), item()} | {:dropped, [item()]}

  @spec push(t(), :steers | :follow_ups, item(), map() | nil) ::
          {:ok, t()} | {:error, :queue_full}
  def push(queue, key, text, at_most \\ nil)

  def push(%__MODULE__{} = queue, :steers, text, at_most) do
    if room?(queue),
      do: {:ok, put_at_most(%{queue | steers: queue.steers ++ [text]}, text, at_most)},
      else: {:error, :queue_full}
  end

  def push(%__MODULE__{follow_ups: follow_ups} = queue, :follow_ups, text, at_most) do
    if length(follow_ups) < @limit,
      do: {:ok, put_at_most(%{queue | follow_ups: follow_ups ++ [text]}, text, at_most)},
      else: {:error, :queue_full}
  end

  @spec put_at_most(t(), item(), map() | nil) :: t()
  def put_at_most(%__MODULE__{} = queue, _text, nil), do: queue

  def put_at_most(%__MODULE__{at_most: map} = queue, %Helyx.Message{id: id}, %{} = cap)
      when is_binary(id),
      do: %{queue | at_most: Map.put(map, id, cap)}

  @spec at_most_for(t(), item()) :: map() | nil
  def at_most_for(%__MODULE__{at_most: map}, %Helyx.Message{id: id}) when is_binary(id),
    do: Map.get(map, id)

  def at_most_for(%__MODULE__{}, _item), do: nil

  @spec drop_at_most(t(), [item()]) :: t()
  def drop_at_most(%__MODULE__{at_most: map} = queue, _items) when map_size(map) == 0, do: queue

  def drop_at_most(%__MODULE__{at_most: map} = queue, items) do
    ids = for %Helyx.Message{id: id} <- items, is_binary(id), do: id
    %{queue | at_most: Map.drop(map, ids)}
  end

  @spec room?(t()) :: boolean()
  def room?(%__MODULE__{steers: steers, sent: sent}),
    do: length(steers) + length(sent) < @limit

  @spec started(t()) :: t()
  def started(%__MODULE__{ends: ends} = queue),
    do: %{queue | ends: %{ends | running: ends.running + 1}}

  @spec ended(t(), item()) :: t()
  def ended(%__MODULE__{ends: %Ends{running: running} = ends} = queue, text) when running > 0,
    do: push_end(%{queue | ends: %{ends | running: running - 1}}, text)

  @spec revoked(t(), [String.t()]) :: t()
  def revoked(%__MODULE__{ends: %Ends{running: running} = ends} = queue, ids),
    do: %{queue | ends: %{ends | running: max(running - length(ids), 0)}}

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
        {drop_at_most(put(queue, from, %{entry | status: :taken}), [plain(text(entry.item))]),
         [{:take, text(entry.item)}]}

      %Sent{from: from, status: :accepted} = entry ->
        {drop_at_most(delete(queue, from), [plain(text(entry.item))]),
         [{:take, text(entry.item)}]}

      _unknown_or_ended ->
        {queue, []}
    end
  end

  @spec answer(t(), reference(), term(), boolean()) :: {t(), [effect()]}
  def answer(%__MODULE__{} = queue, from, reply, open?),
    do: answer_entry(queue, from, Enum.find(queue.sent, &(&1.from == from)), reply, open?)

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
       do: {drop_at_most(delete(queue, from), [text]), [{:notice, turn, text}]}

  defp answer_entry(queue, from, %Sent{status: status, item: {:steer, msg}}, _reply, _open?)
       when status in [:taken, :resolved],
       do: {drop_at_most(delete(queue, from), [msg]), []}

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

      entry ->
        {[entry], []}
    end)
    |> prune_noticed()
  end

  def end_turn(%__MODULE__{} = queue, turn_id, false) do
    {queue, notices} = end_turn(return_ends(queue, :all, false), turn_id, true)
    {queue, more} = abort(queue)
    {queue, notices ++ more}
  end

  defp prune_noticed({queue, effects}) do
    dropped = for {:notice, _turn, item} <- effects, do: plain(item)
    {drop_at_most(queue, dropped), effects}
  end

  @spec abort(t()) :: {t(), [effect()]}
  def abort(%__MODULE__{} = queue) do
    {queue, notices} = settle(return_ends(queue, :all, false))
    dropped = queue.steers ++ queue.follow_ups
    effects = if dropped == [], do: notices, else: notices ++ [{:dropped, dropped}]
    noticed = for {:notice, _turn, item} <- notices, do: plain(item)
    cleared = dropped ++ noticed ++ List.wrap(queue.continue)

    {drop_at_most(
       %{queue | steers: [], follow_ups: [], ends: %{queue.ends | wake: :off}, continue: nil},
       cleared
     ), effects}
  end

  @spec continue(t(), item()) :: t()
  def continue(%__MODULE__{} = queue, message), do: %{queue | continue: message}

  @spec count(t(), [item()]) :: t()
  def count(queue, []), do: queue

  def count(queue, [%Helyx.Message{origin: %{kind: :hook}}]),
    do: %{queue | hook_turns: queue.hook_turns + 1}

  def count(queue, _client), do: %{queue | hook_turns: 0}

  @spec provider_down(t(), boolean()) :: {t(), [effect()]}
  def provider_down(%__MODULE__{} = queue, open?) do
    {queue, effects} = settle(return_ends(queue, :all, open?))
    sent_steers = for %Sent{item: {:steer, item}} <- queue.sent, do: item
    {drop_at_most(%{queue | sent: []}, sent_steers), effects}
  end

  @doc false
  # Requeues in-flight steers and ends when a turn suspends before provider context request.
  @spec suspend(t()) :: {t(), [effect()]}
  def suspend(%__MODULE__{sent: []} = queue), do: {queue, []}

  def suspend(%__MODULE__{sent: sent} = queue) do
    {steers, ends} =
      Enum.reduce(sent, {[], []}, fn
        %Sent{status: status, item: {:steer, msg}}, {s, e} when status in [:pending, :accepted] ->
          {[msg | s], e}

        %Sent{status: status, item: {:end, msg}}, {s, e} when status in [:pending, :accepted] ->
          {s, [msg | e]}

        _other, acc ->
          acc
      end)

    next = %{
      queue
      | sent: [],
        steers: Enum.reverse(steers) ++ queue.steers,
        ends: %{queue.ends | items: Enum.reverse(ends) ++ queue.ends.items}
    }

    {next, []}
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
