defmodule Helyx.TUI.SessionList do
  @moduledoc false

  alias ExRatatui.Style
  alias ExRatatui.Widgets.{Block, Paragraph}
  alias ExRatatui.Widgets.List, as: Rows
  alias Helyx.Sessions.Summary
  alias Helyx.TUI.{Composer, Link}
  require Link

  @prompt_width 60
  # 9999-12-31 23:59:59 UTC; `:calendar` raises far past year 9999.
  @last_second 253_402_300_799
  @model_width 40
  @folder_width 80

  @empty "no other session in this folder"
  @reading "reading the sessions of this folder"

  @enforce_keys [:items]
  defstruct [:items, :task, selected: 0, empty: @empty]

  @type t :: %__MODULE__{
          items: [{String.t(), Path.t() | nil, String.t()}] | nil,
          task: Task.t() | nil,
          selected: non_neg_integer(),
          empty: String.t()
        }

  @spec new(Link.t(), Path.t() | nil) :: t()
  def new(session, cwd),
    do: %__MODULE__{items: nil, task: Task.async(fn -> items(session, cwd) end)}

  defp items(session, cwd) do
    with {:ok, summaries} <- Link.saved(session, cwd),
         do: for(s <- summaries, s.id != session.id, do: {s.id, s.cwd, line(s, is_nil(cwd))})
  end

  @spec read(t(), [{String.t(), Path.t() | nil, String.t()}] | {:error, atom()}) :: t()
  def read(list, {:error, reason}) when Link.wire_error?(reason),
    do: %{list | items: [], empty: "could not list the sessions: " <> Link.error_text(reason)}

  def read(list, items) when is_list(items), do: %{list | items: items}

  @spec close(t()) :: nil
  def close(%__MODULE__{task: task}) do
    Task.shutdown(task, :brutal_kill)
    nil
  end

  @spec key(t(), String.t()) ::
          {:move, t()} | {:pick, String.t(), Path.t() | nil} | :close | :none
  def key(%__MODULE__{items: nil}, code) when code != "esc", do: :none
  def key(%__MODULE__{selected: at} = list, "up"), do: {:move, %{list | selected: max(at - 1, 0)}}

  def key(%__MODULE__{items: items, selected: at} = list, "down"),
    do: {:move, %{list | selected: min(at + 1, max(length(items) - 1, 0))}}

  def key(%__MODULE__{items: []}, "enter"), do: :close

  def key(%__MODULE__{items: items, selected: at}, "enter") do
    {id, cwd, _line} = Enum.at(items, at)
    {:pick, id, cwd}
  end

  def key(_list, "esc"), do: :close
  def key(_list, _code), do: :none

  @spec rows(t(), integer()) :: pos_integer()
  def rows(%__MODULE__{items: items}, room),
    do: Composer.fit(max(length(items || []), 1) + 2, room)

  @spec widget(t()) :: Rows.t() | Paragraph.t()
  def widget(%__MODULE__{items: nil}), do: %Paragraph{text: @reading, block: box()}
  def widget(%__MODULE__{items: []} = list), do: %Paragraph{text: list.empty, block: box()}

  def widget(%__MODULE__{items: items, selected: at}) do
    %Rows{
      items: Enum.map(items, &elem(&1, 2)),
      selected: at,
      highlight_style: %Style{modifiers: [:reversed]},
      block: box()
    }
  end

  defp box,
    do: %Block{borders: [:all], border_type: :rounded, border_style: %Style{fg: :dark_gray}}

  @doc """
  The line of a session: the id, the time of the last activity, the folder
  with `all?`, the model, and the first prompt. The folder, the model, and
  the prompt come from the file, so each gets the clean pass before it
  reaches the terminal, then its width; so does the id, which comes from
  the server over the wire.
  """
  @spec line(Summary.t(), boolean()) :: String.t()
  def line(summary, all?) do
    folder = if all?, do: [folder(summary.cwd)], else: []
    model = summary.model |> one_line() |> take(@model_width)
    prompt = summary.prompt |> one_line() |> take(@prompt_width)
    id = one_line(summary.id)
    Enum.join([id, time(summary.mtime)] ++ folder ++ [model, prompt], "  ")
  end

  @doc "A folder from a file, cleaned, as its last #{@folder_width} code points: the end tells folders apart."
  @spec folder(String.t() | nil) :: String.t()
  def folder(nil), do: ""
  def folder(cwd), do: cwd |> one_line() |> take(-@folder_width)

  @doc """
  The clean pass of a text for the terminal: a whitespace run becomes one
  space, whitespace at the ends goes, and a control or format character or
  a byte that is not UTF-8 becomes `?`. The result has no length bound.
  """
  @spec one_line(String.t()) :: String.t()
  def one_line(text) do
    text
    |> String.replace_invalid("?")
    |> String.split()
    |> Enum.join(" ")
    |> String.replace(~r/\p{C}/u, "?")
  end

  # Count code points (not graphemes) so combining-mark runs cannot blow width.
  defp take(text, count), do: text |> String.to_charlist() |> Enum.take(count) |> List.to_string()

  defp time(mtime) when mtime > @last_second, do: ">9999-12-31"

  defp time(mtime) do
    mtime
    |> :calendar.system_time_to_local_time(:second)
    |> NaiveDateTime.from_erl!()
    |> NaiveDateTime.to_string()
  end
end
