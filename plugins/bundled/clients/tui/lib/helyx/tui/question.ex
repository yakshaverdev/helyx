defmodule Helyx.TUI.Question do
  @moduledoc false

  alias ExRatatui.Event.{Key, Paste}
  alias ExRatatui.Style
  alias ExRatatui.Text.{Line, Span}
  alias ExRatatui.Widgets.{Block, Paragraph}
  alias Helyx.TUI.{Approval, Composer, Link, SessionList, ViewModel, Wrap}
  require Link

  @max_answer_bytes Helyx.Session.max_answer_bytes()

  @dim %Style{modifiers: [:dim]}
  @cursor %Style{modifiers: [:reversed]}

  @enforce_keys [:ask_id, :questions]
  defstruct [
    :ask_id,
    :questions,
    at: 0,
    cursor: 0,
    marks: [],
    other: "",
    answers: [],
    sent?: false
  ]

  @type t :: %__MODULE__{
          ask_id: String.t(),
          questions: [map()],
          at: non_neg_integer(),
          cursor: non_neg_integer(),
          marks: [String.t()],
          other: String.t(),
          answers: [map()],
          sent?: boolean()
        }

  @too_large "not sent: the answers are over #{div(@max_answer_bytes, 1024)} KiB"

  defguard handles?(question, event)
           when question != nil and (is_struct(event, Key) or is_struct(event, Paste))

  @spec sync(map()) :: map()
  def sync(%{vm: %ViewModel{asks: asks}, question: question} = state) do
    ask = Enum.find(asks, &picker?/1)
    %{state | question: picker(question, ask)}
  end

  # Validate form fields and bounds here since any tool can emit a `form` block.
  @spec picker?(Helyx.Session.Snapshot.ask()) :: boolean()
  def picker?(%{request: %{"kind" => "form"} = request}), do: form?(request)
  def picker?(%{request: %{"kind" => "approval"} = request}), do: Approval.readable?(request)
  def picker?(%{request: %{"kind" => _kind}}), do: false
  def picker?(%{tool: "question", request: request}), do: form?(request)
  def picker?(_ask), do: false

  defp form?(%{"questions" => questions}) when is_list(questions) and questions != [],
    do: length(questions) <= 4 and Enum.all?(questions, &question?/1)

  defp form?(_request), do: false

  defp question?(%{"question" => text, "header" => header, "options" => options} = item)
       when is_list(options) do
    bytes?(text, 1, 1_000) and bytes?(header, 1, 48) and length(String.to_charlist(header)) <= 12 and
      Map.get(item, "multi_select", false) in [true, false] and length(options) in 2..4 and
      Enum.all?(options, &option?/1) and Enum.uniq_by(options, & &1["label"]) == options
  end

  defp question?(_item), do: false

  defp option?(%{"label" => label, "description" => text}),
    do: bytes?(label, 1, 60) and bytes?(text, 0, 300)

  defp option?(_option), do: false

  defp bytes?(text, min, max), do: is_binary(text) and byte_size(text) in min..max

  defp picker(_question, nil), do: nil
  defp picker(%{ask_id: id} = question, %{ask_id: id}), do: question
  defp picker(_question, %{request: %{"kind" => "approval"}} = ask), do: Approval.new(ask)

  defp picker(_question, %{ask_id: id, request: %{"questions" => questions}}) do
    questions =
      Enum.map(questions, &Map.update!(&1, "question", fn t -> SessionList.one_line(t) end))

    %__MODULE__{ask_id: id, questions: questions}
  end

  @spec handle(struct(), map()) :: {:noreply, map()}
  def handle(event, %{question: %Approval{}} = state), do: Approval.handle(event, state)
  def handle(_event, %{question: %__MODULE__{sent?: true}} = state), do: {:noreply, state}

  def handle(%Key{kind: kind} = key, state) when kind in ["press", "repeat"],
    do: {:noreply, key(state, key)}

  def handle(%Paste{content: content}, state) do
    text =
      content
      |> Helyx.Text.cap(@max_answer_bytes, :head)
      |> String.replace(["\r\n", "\r", "\n"], " ")

    {:noreply, other(state, state.question.other <> Wrap.sanitize(text))}
  end

  def handle(_event, state), do: {:noreply, state}

  defp key(state, %Key{modifiers: modifiers}) when modifiers not in [[], ["shift"]], do: state

  defp key(%{question: q} = state, %Key{code: "up"}),
    do: %{state | question: %{q | cursor: max(q.cursor - 1, 0)}}

  defp key(%{question: q} = state, %Key{code: "down"}),
    do: %{state | question: %{q | cursor: min(q.cursor + 1, length(options(q)))}}

  defp key(state, %Key{code: "backspace"}),
    do: other(state, String.slice(state.question.other, 0..-2//1))

  defp key(%{question: q} = state, %Key{code: "enter", kind: "press"}) do
    case answer(q) do
      nil -> state
      answer -> next(state, answer)
    end
  end

  defp key(%{question: q} = state, %Key{code: " "}) do
    case Enum.at(options(q), q.cursor) do
      nil -> other(state, q.other <> " ")
      %{"label" => label} -> mark(state, label)
    end
  end

  defp key(state, %Key{code: code}) do
    if String.length(code) == 1 and Wrap.drop_controls(code) == code,
      do: other(state, state.question.other <> code),
      else: state
  end

  defp other(%{question: q} = state, text) do
    text = Helyx.Text.cap(text, @max_answer_bytes, :head)
    %{state | question: %{q | other: text, cursor: length(options(q))}}
  end

  defp mark(%{question: q} = state, label) do
    marks = if label in q.marks, do: List.delete(q.marks, label), else: q.marks ++ [label]
    if multi?(q), do: %{state | question: %{q | marks: marks}}, else: state
  end

  defp answer(%__MODULE__{} = q) do
    options = options(q)
    labels = for %{"label" => label} <- options, do: label
    marks = Enum.filter(labels, &(&1 in q.marks))

    cond do
      q.cursor == length(options) and q.other == "" ->
        nil

      q.cursor == length(options) ->
        %{"selected" => if(multi?(q), do: marks, else: []), "other" => q.other}

      multi?(q) and marks != [] ->
        %{"selected" => marks}

      true ->
        %{"selected" => [Enum.at(labels, q.cursor)]}
    end
  end

  # Ensure accumulated answers plus worst-case remaining options fit Core's answer byte bound.
  defp next(%{question: q} = state, answer) do
    answers = q.answers ++ [answer]

    cond do
      not fits?(q.questions, answers) ->
        %{state | vm: ViewModel.reject(state.vm, @too_large)}

      q.at + 1 < length(q.questions) ->
        fresh = %__MODULE__{ask_id: q.ask_id, questions: q.questions}
        %{state | question: %{fresh | at: q.at + 1, answers: answers}}

      true ->
        send_answers(state, answers)
    end
  end

  defp fits?(questions, answers) do
    later = for question <- Enum.drop(questions, length(answers)), do: longest(question) + 1
    {:ok, size} = Helyx.Message.encoded_size(%{"answers" => answers})
    size + Enum.sum(later) <= @max_answer_bytes
  end

  defp longest(question) do
    sizes =
      for %{"label" => label} <- question["options"] do
        {:ok, size} = Helyx.Message.encoded_size(%{"selected" => [label]})
        size
      end

    Enum.max(sizes)
  end

  defp send_answers(%{question: q} = state, answers) do
    case Link.answer(state.session, q.ask_id, %{"answers" => answers}) do
      :ok -> %{state | question: %{q | sent?: true}}
      {:error, reason} -> %{state | vm: ViewModel.reject(state.vm, reject(reason))}
    end
  end

  @spec reject(term()) :: String.t()
  def reject(:invalid_answer), do: @too_large

  def reject(:not_waiting), do: "not sent: the question is closed"
  def reject(:session_not_found), do: "not sent: the session ended"
  def reject(reason) when Link.wire_error?(reason), do: Link.error_text(reason)

  defp question(%__MODULE__{questions: questions, at: at}), do: Enum.at(questions, at)

  defp options(q), do: question(q)["options"]
  defp multi?(q), do: question(q)["multi_select"] == true

  @spec rows(t() | Approval.t(), integer(), integer()) :: pos_integer()
  def rows(%Approval{} = a, width, room), do: Approval.rows(a, width, room)

  def rows(%__MODULE__{} = q, width, room),
    do: Composer.fit(length(text_rows(q, width)) + length(options(q)) + 3, room)

  defp text_rows(q, width),
    do: Wrap.rows(question(q)["question"], max(width - 2, 1))

  @spec widgets(t() | Approval.t(), ExRatatui.Layout.Rect.t()) ::
          [{Paragraph.t(), ExRatatui.Layout.Rect.t()}]
  def widgets(%Approval{} = a, area), do: Approval.widgets(a, area)

  def widgets(%__MODULE__{} = q, area) do
    options = options(q)
    room = max(area.height - 2 - length(options) - 1, 0)

    text =
      q
      |> text_rows(area.width)
      |> Enum.take(room)
      |> Enum.map(&%Line{spans: [%Span{content: &1}]})

    lines =
      if q.sent?,
        do: [%Line{spans: [%Span{content: "answer sent", style: @dim}]}],
        else: text ++ Enum.with_index(options, &option(q, &1, &2)) ++ [other_line(q, area.width)]

    [{%Paragraph{text: lines, block: box(q)}, area}]
  end

  defp option(q, %{"label" => label, "description" => description}, index) do
    pointer = if index == q.cursor, do: "› ", else: "  "
    mark = if multi?(q), do: if(label in q.marks, do: "[x] ", else: "[ ] "), else: ""

    %Line{
      spans: [
        %Span{content: pointer <> mark <> SessionList.one_line(label)},
        %Span{content: "  " <> SessionList.one_line(description), style: @dim}
      ]
    }
  end

  # Bound tail scan to 4 bytes/column so long inputs stay O(width).
  defp other_line(q, width) do
    pointer = if q.cursor == length(options(q)), do: "› ", else: "  "
    columns = max(width - 12, 1)
    shown = q.other |> Helyx.Text.cap(4 * columns, :tail) |> tail(columns)

    %Line{
      spans: [
        %Span{content: pointer <> "Other: ", style: @dim},
        %Span{content: shown},
        %Span{content: " ", style: @cursor}
      ]
    }
  end

  defp tail(text, columns) do
    text
    |> String.graphemes()
    |> Enum.reverse()
    |> Enum.reduce_while({[], 0}, fn grapheme, {kept, used} ->
      used = used + Wrap.columns(grapheme)
      if used > columns, do: {:halt, {kept, used}}, else: {:cont, {[grapheme | kept], used}}
    end)
    |> elem(0)
    |> Enum.join()
  end

  defp box(q) do
    place =
      if length(q.questions) > 1,
        do: " #{q.at + 1}/#{length(q.questions)}",
        else: ""

    %Block{
      borders: [:all],
      border_type: :rounded,
      border_style: %Style{fg: :blue},
      title: %Span{content: " " <> SessionList.one_line(question(q)["header"]) <> place <> " "}
    }
  end
end
