defmodule Helyx.TUI.ViewModel do
  @moduledoc """
  The TUI's view of a session: a pure fold over `Helyx.Event`.

  The TUI holds no session state of its own. Every event goes through `apply/2` and the screen
  renders from the result, so the fold is testable with scripted event lists.

  `cells` is an ordered `:array` of every cell, open or closed; a cell is a message, a tool
  cell, a stop, a notice, or a run of information lines. `reason` and `expanded?` are
  client-local. `streaming` is the open assistant message as a reversed block list, newest first.
  `usage` and `context` are the totals and context state of footer row 2: they start from the
  snapshot, and each live message adds to them. `asks` and `ui_blocks` reflect the snapshot and
  live `:ask`/`:ui_block` events.

  `seq` is the `seq` of the snapshot or of the last event applied: events at or below `seq` are
  ignored. `instance_id` identifies the session instance for reconnect replay.
  """

  alias Helyx.{Event, Message}
  alias Helyx.Session.{Snapshot, Totals}
  alias Helyx.TUI.{CallLine, Footer, ViewModel.Cut, ViewModel.UIBlocks}

  # Initialize `cells` at runtime; an `:array` literal in `defstruct` breaks Dialyzer's opaque type.
  defstruct model: nil,
            session_id: nil,
            instance_id: nil,
            cells: nil,
            open: %{},
            streaming: nil,
            running?: false,
            queue: %{steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0},
            reason: nil,
            expanded?: false,
            usage: %Totals{},
            context: nil,
            asks: [],
            ui_blocks: [],
            seq: 0

  @type tool_cell :: {:tool, Message.ToolCall.t() | nil, String.t(), Message.t() | nil}
  @type cell ::
          Message.t()
          | tool_cell()
          | {:stop, :max_tokens | :refused}
          | {:notice, String.t()}
          | {:infos, [String.t(), ...]}

  @type t :: %__MODULE__{
          model: String.t(),
          session_id: String.t() | nil,
          instance_id: String.t() | nil,
          cells: :array.array(cell()),
          open: %{String.t() => :queue.queue(non_neg_integer())},
          streaming: [Message.block() | tool_cell()] | nil,
          running?: boolean(),
          queue: %{
            steers: non_neg_integer(),
            follow_ups: non_neg_integer(),
            running: non_neg_integer(),
            held: non_neg_integer(),
            waiting: non_neg_integer()
          },
          reason: String.t() | nil,
          expanded?: boolean(),
          usage: Totals.t(),
          context: Totals.context() | nil,
          asks: [Snapshot.ask()],
          ui_blocks: [Snapshot.ui_block()],
          seq: non_neg_integer()
        }

  @delta_keys [:text_delta, :thinking_delta, :tool_call]

  @doc """
  Folds one event into the view model. A known type with a broken payload,
  such as a `message_start` with no message, or an unknown role or delta kind,
  is a bug in Core and crashes. Events at or below `seq` leave the view model
  unchanged; unknown event types advance only `seq`. Unknown block kinds stay
  in the message and render as placeholders in `Helyx.TUI.Transcript`.
  """
  @spec apply(t(), Event.t()) :: t()
  def apply(%__MODULE__{seq: last} = vm, %Event{seq: seq}) when seq <= last, do: vm

  def apply(vm, %Event{seq: seq, instance_id: instance_id} = event),
    do: %{fold(vm, event) | seq: seq, instance_id: instance_id}

  defp fold(vm, %Event{type: :turn_start}), do: %{vm | running?: true}

  defp fold(vm, %Event{type: :turn_end, data: data}) do
    vm = %{vm | running?: false, ui_blocks: []}

    case data do
      %{outcome: :done} -> vm
      %{outcome: :aborted} -> add_cell(vm, {:notice, "aborted"})
      %{outcome: :error, error: error} -> add_cell(vm, {:notice, "error: " <> error})
    end
  end

  defp fold(vm, %Event{type: :message_start, data: data}) do
    %{message: %Message{role: role}} = data
    if role == :assistant, do: %{vm | streaming: []}, else: vm
  end

  defp fold(vm, %Event{type: :message_update, data: data}) do
    case Map.to_list(Map.take(data, @delta_keys)) do
      [{:text_delta, delta}] when is_binary(delta) -> stream(vm, {:text_delta, delta})
      [{:thinking_delta, delta}] when is_binary(delta) -> stream(vm, {:thinking_delta, delta})
      [{:tool_call, %Message.ToolCall{} = call}] -> stream(vm, {:tool_call, call})
    end
  end

  defp fold(vm, %Event{type: :message_end, data: data}) do
    case data do
      %{message: %Message{role: :tool_result}} ->
        vm

      %{message: %Message{role: :assistant} = message} ->
        add_message(%{vm | streaming: nil}, message)

      %{message: %Message{role: :user} = message} ->
        add_message(vm, message)
    end
  end

  defp fold(vm, %Event{type: :tool_execution_end, data: data}) do
    %{message: %Message{role: :tool_result, tool_call_id: id} = result} = data
    add_message(%{vm | ui_blocks: UIBlocks.drop_call(vm.ui_blocks, id)}, result)
  end

  defp fold(vm, %Event{type: :queue_update, data: data}), do: %{vm | queue: queue(data)}

  defp fold(vm, %Event{type: :model_change, data: data}) do
    %{model: model} = data
    add_info(%{vm | model: model}, "model: " <> Footer.model(model))
  end

  defp fold(vm, %Event{type: :compaction, data: data}) do
    %{trigger: trigger, tokens_before: before, tokens_after: after_} = data
    counts = if before && after_, do: ": #{tokens(before)} → #{tokens(after_)} tokens", else: ""
    vm = %{vm | context: Totals.compacted(vm.context, after_)}
    add_info(vm, "compacted" <> counts <> if(trigger == :auto, do: " (auto)", else: ""))
  end

  defp fold(vm, %Event{type: :notice, data: data}) do
    %{text: text} = data
    add_cell(vm, {:notice, text})
  end

  defp fold(vm, %Event{type: :steer_unconfirmed, data: data}) do
    %{message: message} = data

    add_cell(
      vm,
      {:notice,
       "the steer was not confirmed; send it again if needed: " <> Helyx.Message.text(message)}
    )
  end

  defp fold(vm, %Event{type: :resume_id, data: data}) do
    %{provider: provider, lost: lost, cut: cut} = data
    lost_text = "#{provider} lost its own session; a fresh one got the transcript"
    vm = if lost, do: add_cell(vm, {:notice, lost_text}), else: vm
    cut_text = "#{provider} got the transcript without its #{cut} oldest messages"
    if cut > 0, do: add_cell(vm, {:notice, cut_text}), else: vm
  end

  defp fold(vm, %Event{type: :ask, data: data}) do
    %{ask_id: _, call_id: _, tool: _, request: _} = data
    %{vm | asks: vm.asks ++ [data]}
  end

  defp fold(vm, %Event{type: :ask_end, data: data}) do
    %{ask_id: id} = data
    %{vm | asks: Enum.reject(vm.asks, &(&1.ask_id == id))}
  end

  defp fold(vm, %Event{type: :ui_block, data: data}),
    do: %{vm | ui_blocks: UIBlocks.put(vm.ui_blocks, data)}

  defp fold(vm, %Event{}), do: vm

  defp queue(%{steers: _, follow_ups: _, running: _, held: _, waiting: _} = counts),
    do: Map.take(counts, [:steers, :follow_ups, :running, :held, :waiting])

  # Integer arithmetic avoids float overflow on large schema counts.
  defp tokens(n) when n < 1000, do: Integer.to_string(n)
  defp tokens(n), do: "#{div(n + 500, 1000)}k"

  @doc """
  The view model of `session_id` from its snapshot; `session_id` goes into
  agent call lines (`Helyx.TUI.CallLine.line/2`). Snapshot messages fold in
  order so live and snapshot paths share one pairing rule. A tail snapshot
  with nonzero `older` prepends `<older> older messages`, and `persisting: false`
  appends the `Helyx.Reason.text(:not_saved)` notice.
  """
  @spec from_snapshot(Snapshot.t(), String.t() | nil) :: t()
  def from_snapshot(%Snapshot{messages: messages, turn: turn} = snapshot, session_id \\ nil) do
    vm = %__MODULE__{
      model: snapshot.model,
      session_id: session_id,
      instance_id: snapshot.instance_id,
      cells: :array.new(),
      running?: turn != nil,
      queue: queue(snapshot.queue),
      usage: snapshot.usage,
      context: snapshot.context,
      asks: snapshot.asks,
      ui_blocks: snapshot.ui_blocks,
      seq: snapshot.seq
    }

    vm = if snapshot.older > 0, do: add_info(vm, "#{snapshot.older} older messages"), else: vm
    vm = Enum.reduce(messages, vm, &add_cells(&2, &1))
    vm = %{vm | streaming: streaming(turn, vm.session_id)}
    if snapshot.persisting, do: vm, else: add_cell(vm, {:notice, Helyx.Reason.text(:not_saved)})
  end

  @doc "The view of a subscribe reply: a snapshot replaces the fold, a replay adds its events."
  @spec subscribed(t() | nil, Snapshot.t() | {:replay, [Event.t()]}, String.t() | nil) :: t()
  def subscribed(vm, reply, session_id \\ nil)

  def subscribed(old, %Snapshot{} = snapshot, session_id) do
    vm = from_snapshot(snapshot, session_id)
    %{vm | expanded?: match?(%{expanded?: true}, old)}
  end

  def subscribed(vm, {:replay, events}, _session_id),
    do: Enum.reduce(events, vm, &__MODULE__.apply(&2, &1))

  defp streaming(%{partial: %Message{role: :assistant} = partial}, session_id),
    do: Enum.reduce(partial.content, [], &add_streamed(&2, &1, session_id))

  defp streaming(%{partial: nil}, _session_id), do: nil
  defp streaming(nil, _session_id), do: nil

  @doc "The cells, oldest first, as a list. For tests and the benchmark."
  @spec cells(t()) :: [cell()]
  def cells(%__MODULE__{cells: cells}), do: :array.to_list(cells)

  @doc """
  The nearest user message older (`:older`) or newer (`:newer`) than the
  cell at `position`, as `{position, text}`, or nil. The text is
  `Helyx.Message.text/1`. A nil position is past the newest cell.
  """
  @spec prompt(t(), non_neg_integer() | nil, :older | :newer) ::
          {non_neg_integer(), String.t()} | nil
  def prompt(%__MODULE__{cells: cells}, position, direction) do
    start = position || :array.size(cells)

    range =
      if direction == :older,
        do: (start - 1)..0//-1,
        else: (start + 1)..(:array.size(cells) - 1)//1

    Enum.find_value(range, fn at ->
      case :array.get(at, cells) do
        %Message{role: :user} = message -> {at, Message.text(message)}
        _cell -> nil
      end
    end)
  end

  @doc "Adds a notice from the client itself, such as a rejected command."
  @spec notice(t(), String.t()) :: t()
  def notice(vm, text) when is_binary(text), do: add_cell(vm, {:notice, text})

  @doc "Adds information from the client itself, such as a resumed session."
  @spec info(t(), String.t()) :: t()
  def info(vm, text) when is_binary(text), do: add_info(vm, text)

  @doc "Sets the reason the footer shows for a rejected input."
  @spec reject(t(), String.t()) :: t()
  def reject(vm, reason) when is_binary(reason), do: %{vm | reason: reason}

  @doc "Clears the reason. The TUI calls it on a key press, a paste, or a mouse press."
  @spec clear_reason(t()) :: t()
  def clear_reason(vm), do: %{vm | reason: nil}

  @doc "Switches tool results between four lines and their full text."
  @spec toggle_expanded(t()) :: t()
  def toggle_expanded(vm), do: %{vm | expanded?: not vm.expanded?}

  defp stream(vm, {:tool_call, call}),
    do: %{vm | streaming: add_streamed(vm.streaming || [], call, vm.session_id)}

  defp stream(vm, delta), do: %{vm | streaming: Message.add_block(vm.streaming || [], delta)}

  defp add_streamed(streaming, %Message.ToolCall{} = call, session_id),
    do: [tool_cell(call, nil, session_id) | streaming]

  defp add_streamed(streaming, block, _session_id), do: [block | streaming]

  defp add_message(vm, message) do
    vm = add_cells(vm, message)
    %{vm | usage: Totals.add(vm.usage, message), context: Totals.context(vm.context, message)}
  end

  defp add_cells(vm, %Message{role: :user} = message), do: add_cell(vm, Cut.message(message))

  defp add_cells(vm, %Message{role: :assistant, content: content} = message) do
    vm =
      for %Message.ToolCall{id: id} = call <- content,
          reduce: add_cell(vm, Cut.message(message)) do
        vm ->
          position = :array.size(vm.cells)
          open = Map.update(vm.open, id, :queue.from_list([position]), &:queue.in(position, &1))
          cell = tool_cell(call, nil, vm.session_id)
          %{vm | open: open, cells: :array.set(position, cell, vm.cells)}
      end

    if message.stop_reason in [:max_tokens, :refused],
      do: add_cell(vm, {:stop, message.stop_reason}),
      else: vm
  end

  # Close the oldest open cell matching `id`; unmatched results render as orphan cells.
  defp add_cells(vm, %Message{role: :tool_result, tool_call_id: id} = result)
       when is_map_key(vm.open, id) do
    {{:value, position}, queue} = :queue.out(Map.fetch!(vm.open, id))

    open =
      if :queue.is_empty(queue), do: Map.delete(vm.open, id), else: Map.put(vm.open, id, queue)

    cell = put_elem(:array.get(position, vm.cells), 3, Cut.message(result))
    %{vm | open: open, cells: :array.set(position, cell, vm.cells)}
  end

  defp add_cells(vm, %Message{role: :tool_result} = result),
    do: add_cell(vm, {:tool, nil, "a tool result with no call", Cut.message(result)})

  defp add_cell(vm, cell), do: %{vm | cells: :array.set(:array.size(vm.cells), cell, vm.cells)}

  defp add_info(vm, text) do
    last = :array.size(vm.cells) - 1

    case last >= 0 and :array.get(last, vm.cells) do
      {:infos, texts} -> %{vm | cells: :array.set(last, {:infos, texts ++ [text]}, vm.cells)}
      _cell -> add_cell(vm, {:infos, [text]})
    end
  end

  defp tool_cell(call, result, session_id),
    do: {:tool, call, CallLine.line(call, session_id), result}
end
