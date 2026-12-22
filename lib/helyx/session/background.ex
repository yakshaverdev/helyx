defmodule Helyx.Session.Background do
  @moduledoc false

  alias Helyx.Message
  alias Helyx.Session.Id

  # Live runs and unconsumed ends share @max_places.
  defstruct waiting: []

  @type t :: %__MODULE__{waiting: [String.t()]}

  @max_places 16

  # Capped well below Message.cut_result/1 so the <background> header line is never truncated.
  @max_start_bytes 4_096

  @head ~r/\A<background id="([A-Za-z0-9_-]{12})" status="([a-z]+)">\n/

  @lost "The session stopped while this background command ran, and its end was lost. " <>
          "The command may have run in full or in part. " <>
          "Check its effects before you run it again. " <>
          "Its output file was deleted with the session."

  @spec reserve(t(), non_neg_integer(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def reserve(%__MODULE__{waiting: waiting}, live, _dir)
      when live + length(waiting) >= @max_places,
      do:
        {:error,
         "#{@max_places} background runs are live or have an end that no turn took; " <>
           "a turn must take an end before another run starts"}

  # Restrict permissions since background output files may contain secrets.
  def reserve(%__MODULE__{}, _live, dir) do
    case with(:ok <- File.mkdir_p(dir), do: File.chmod(dir, 0o700)) do
      :ok ->
        {:ok, Id.new()}

      {:error, reason} ->
        {:error, "the background folder could not be made: #{:file.format_error(reason)}"}
    end
  end

  @spec ended(t(), term()) :: t()
  def ended(%__MODULE__{} = places, {:background, id}),
    do: %{places | waiting: [id | places.waiting]}

  @spec taken(t(), String.t()) :: t()
  def taken(%__MODULE__{} = places, id), do: %{places | waiting: List.delete(places.waiting, id)}

  @spec start(String.t(), String.t()) :: String.t()
  def start(id, text), do: wrap(id, "started", binary_slice(text, 0, @max_start_bytes))

  @spec started_id(term()) :: String.t() | nil
  def started_id({_status, text}) when is_binary(text) do
    case parse(text) do
      [{id, "started"}] -> id
      _ -> nil
    end
  end

  def started_id({_status, text, _blocks}), do: started_id({:ok, text})
  def started_id(_other), do: nil

  @spec end_message(String.t(), {:ok | :error, String.t()} | {:ok | :error, String.t(), list()}) ::
          Message.t()
  def end_message(id, {status, text, _ui_blocks}), do: end_message(id, {status, text})
  def end_message(id, {:ok, text}), do: message(id, wrap(id, "done", text))
  def end_message(id, {:error, text}), do: message(id, wrap(id, "error", text))

  defp message(id, text), do: Message.user(text, %{kind: :background, id: id})

  @spec lost([Message.t()]) :: [Message.t()]
  def lost(transcript) do
    ended =
      for %Message{role: :user} = m <- transcript, {id, _} <- head(m), into: MapSet.new(), do: id

    for %Message{role: :tool_result} = m <- transcript,
        {id, "started"} <- head(m),
        id not in ended,
        do: message(id, wrap(id, "lost", @lost))
  end

  defp head(%Message{content: [%Message.Text{text: "<background " <> _ = text} | _]}),
    do: parse(text)

  defp head(%Message{}), do: []

  defp parse(text) do
    case Regex.run(@head, text, capture: :all_but_first) do
      [id, status] -> [{id, status}]
      nil -> []
    end
  end

  defp wrap(id, status, text),
    do: ~s(<background id="#{id}" status="#{status}">\n#{text}\n</background>)
end
