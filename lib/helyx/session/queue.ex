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

  defstruct steers: [], follow_ups: [], sent: [], ends: %Ends{}, continue: nil, hook_turns: 0

  @type item :: Helyx.Message.t()
  @type text :: item() | {:end, item()}
  @type t :: %__MODULE__{
          steers: [item()],
          follow_ups: [item()],
          sent: [Sent.t()],
          ends: Ends.t(),
          continue: item() | nil,
          hook_turns: non_neg_integer()
        }
  @type effect ::
          {:take, text()} | {:notice, String.t(), item()} | {:dropped, [item()]}

  @spec push(t(), :steers | :follow_ups, item()) :: {:ok, t()} | {:error, :queue_full}
  def push(%__MODULE__{} = queue, :steers, text) do
    if room?(queue),
      do: {:ok, %{queue | steers: queue.steers ++ [text]}},
      else: {:error, :queue_full}
  end

  def push(%__MODULE__{follow_ups: follow_ups} = queue, :follow_ups, text) do
    if length(follow_ups) < @limit,
      do: {:ok, %{queue | follow_ups: follow_ups ++ [text]}},
      else: {:error, :queue_full}
  end

  @spec room?(t()) :: boolean()
  def room?(%__MODULE__{steers: steers, sent: sent}),
    do: length(steers) + length(sent) < @limit

  @spec started(t()) :: t()
  def started(%__MODULE__{ends: ends} = queue),
    do: %{queue | ends: %{ends | running: ends.running + 1}}

  @spec ended(t(), item()) :: t()
  def ended(%__MODULE__{ends: %Ends{running: running}} = queue, text) when running > 0,
    do: push_end(%{queue | ends: %{queue.ends | running: running - 1}}, text)

  @spec revoked(t(), [String.t()]) :: t()
  def revoked(%__MODULE__{ends: %Ends{running: running} = ends} = queue, ids)
      when length(ids) <= running,
      do: %{queue | ends: %{ends | running: running - length(ids)}}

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
        {put(queue, from, %{entry | status: :taken}), [{:take, text(entry.item)}]}

      %Sent{from: from, status: :accepted} = entry ->
        {delete(queue, from), [{:take, text(entry.item)}]}

      _unknown_or_ended ->
        {queue, []}
    end
  end

  @spec answer(t(), reference(), term(), boolean()) :: {t(), [effect()]}
  def answer(%__MODULE__{} = queue, from, reply, open?) do
    case Enum.find(queue.sent, &(&1.from == from)) do
      %Sent{status: status} = entry
      when reply == :rejected and status not in [:accepted, :taken, :resolved] ->
        {requeue(delete(queue, from), entry.item), []}

      %Sent{status: :pending} = entry ->
        {put(queue, from, %{entry | status: :accepted}), []}

      %Sent{status: {:ended, _turn}, item: {:end, text}} ->
        {give_back(delete(queue, from), [text], open?), []}

      %Sent{status: {:ended, turn}, item: {:steer, text}} ->
        {delete(queue, from), [{:notice, turn, text}]}

      %Sent{status: status} when status in [:taken, :resolved] ->
        {delete(queue, from), []}

      nil ->
        {queue, []}
    end
  end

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
  end

  def end_turn(%__MODULE__{} = queue, turn_id, false) do
    {queue, notices} = end_turn(return_ends(queue, :all, false), turn_id, true)
    {queue, more} = abort(queue)
    {queue, notices ++ more}
  end

  @spec abort(t()) :: {t(), [effect()]}
  def abort(%__MODULE__{} = queue) do
    {queue, notices} = settle(return_ends(queue, :all, false))
    dropped = queue.steers ++ queue.follow_ups
    effects = if dropped == [], do: notices, else: notices ++ [{:dropped, dropped}]

    {%{queue | steers: [], follow_ups: [], ends: %{queue.ends | wake: :off}, continue: nil},
     effects}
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
    {%{queue | sent: []}, effects}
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
