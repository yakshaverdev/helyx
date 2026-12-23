defmodule Helyx.TUI.Footer do
  @moduledoc """
  The footer of the TUI: two dim rows under the composer, with no key
  hints but the one of a first Ctrl+C. Row 1 is the location: the working
  directory, with the home directory as `~`, and the git branch. Row 2 is
  the model, the turn state, and the session counts, with the reason of a
  rejected input first and in red.
  """

  alias ExRatatui.Style
  alias ExRatatui.Text.{Line, Span}
  alias ExRatatui.Widgets.Paragraph
  alias Helyx.TUI.ViewModel

  @model_bytes 256
  @dim %Style{modifiers: [:dim]}
  @bad %Style{fg: :red}
  @bold %Style{modifiers: [:bold]}
  @warn %Style{fg: :yellow}

  @rows 2

  @tick_ms 100
  @frames List.to_tuple(~w(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏))

  @git_ms 2000
  @branch_bytes 256

  # Silence stderr (avoid corrupting TUI), use `-C` instead of port `:cd`, and kill git on stdin EOF.
  @run_git ~S"""
  exec 3<&0 2>/dev/null
  "$0" -C "$1" branch --show-current </dev/null &
  git=$!
  (read -r _ <&3; kill -KILL "$git") &
  watch=$!
  wait "$git"
  status=$?
  kill "$watch"
  exit "$status"
  """

  @doc """
  The text of row 1: `cwd`, with the home directory as `~`, and `branch`
  when it is not nil. A character of Unicode category C, or a run of
  bytes that is not UTF-8, shows as `?`.
  """
  @spec location(String.t() | nil, String.t() | nil) :: String.t()
  def location(nil, _branch), do: ""

  def location(cwd, branch) do
    suffix = if branch, do: " (#{branch})", else: ""
    clean(tilde(Path.expand(cwd)) <> suffix)
  end

  @doc """
  A model as a row shows it: the server sends any string, so the row
  takes at most the #{@model_bytes} bytes of a model ref, cleaned.
  """
  @spec model(String.t()) :: String.t()
  def model(model), do: model |> Helyx.Text.cap(@model_bytes, :head) |> clean()

  @doc """
  The branch that `git branch --show-current` prints in `cwd`, cut at
  #{@branch_bytes} bytes, or nil. It blocks for up to #{@git_ms} ms, so
  the TUI calls it in a task. No git, a port that cannot open, a timeout,
  a non-zero exit, or no output (a detached HEAD) gives nil.
  """
  @spec branch(String.t() | nil) :: String.t() | nil
  def branch(nil), do: nil
  def branch(cwd), do: branch(cwd, System.find_executable("git"), @git_ms)

  @doc false
  def branch(_cwd, nil, _timeout_ms), do: nil

  def branch(cwd, git, timeout_ms) do
    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        args: ["-c", @run_git, git, cwd]
      ])

    collect(port, "", System.monotonic_time(:millisecond) + timeout_ms)
  rescue
    _no_port in [ErlangError, SystemLimitError] -> nil
  end

  # Re-check deadline before `receive` since queued messages take precedence over `after`.
  defp collect(port, acc, deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      left when left <= 0 ->
        kill(port)

      left ->
        receive do
          {^port, {:data, data}} ->
            acc = acc <> data
            collect(port, binary_part(acc, 0, min(byte_size(acc), @branch_bytes)), deadline)

          {^port, {:exit_status, 0}} ->
            case String.trim_trailing(acc, "\n") do
              "" -> nil
              name -> name
            end

          {^port, {:exit_status, _failed}} ->
            nil
        after
          left -> kill(port)
        end
    end
  end

  defp kill(port) do
    Port.close(port)
    nil
  rescue
    ArgumentError -> nil
  end

  @doc """
  The busy state after a change of `vm`: a start time when a turn starts
  to run, nil when it stops. After the mount, the start is when this
  client saw the `turn_start` event.
  """
  @spec busy(%{started: integer(), elapsed: non_neg_integer()} | nil, ViewModel.t()) ::
          %{started: integer(), elapsed: non_neg_integer()} | nil
  def busy(nil, %ViewModel{running?: true}),
    do: %{started: System.monotonic_time(:millisecond), elapsed: 0}

  def busy(_busy, %ViewModel{running?: false}), do: nil
  def busy(busy, _vm), do: busy

  @doc "The rows of the footer."
  @spec rows() :: pos_integer()
  def rows, do: @rows

  @doc "The ms between two frames of the busy indicator. The TUI ticks at this rate while a turn runs."
  @spec tick_ms() :: pos_integer()
  def tick_ms, do: @tick_ms

  @doc """
  The two rows: `location`, then the state of `vm` and the queue counts, with
  the `hint` after the reason. A true `loading`, while a switch opens a
  session, puts "loading the session" first. A row does not wrap.
  """
  @spec widget(
          String.t(),
          ViewModel.t(),
          %{elapsed: non_neg_integer()} | nil,
          term(),
          String.t() | nil,
          boolean()
        ) :: Paragraph.t()
  def widget(location, %ViewModel{} = vm, busy, scroll, hint, loading \\ false) do
    %{steers: steers, follow_ups: follow_ups, running: running, held: held, waiting: waiting} =
      vm.queue

    queued = if steers + follow_ups > 0, do: ["queued #{steers}+#{follow_ups}"], else: []

    background =
      for {n, label} <- [{running, "running"}, {held, "held"}, {waiting, "waiting"}],
          n > 0,
          do: "#{n} #{label}"

    scrolled = if scroll, do: ["scrolled"], else: []
    loading = if loading, do: [{"loading the session", @bold}], else: []

    status =
      (loading ++
         [model(vm.model), run_state(busy)] ++
         usage(vm) ++
         queued ++
         background ++
         scrolled)
      |> Enum.map(&span/1)
      |> Enum.intersperse(%Span{content: " · ", style: @dim})

    # Put reason first so a long model name on a non-wrapping row cannot hide it.
    reason = if vm.reason, do: [%Span{content: "✕ #{vm.reason} ", style: @bad}], else: []
    hint = if hint, do: [%Span{content: "#{hint} ", style: @bold}], else: []

    %Paragraph{
      text: [
        %Line{spans: [%Span{content: location, style: @dim}]},
        %Line{spans: reason ++ hint ++ status}
      ]
    }
  end

  defp span({text, style}), do: %Span{content: text, style: style}
  defp span(text), do: %Span{content: text, style: @dim}

  defp usage(%ViewModel{usage: totals} = vm) do
    prompt = totals.input + totals.cache_read + totals.cache_write

    tokens =
      if prompt + totals.output > 0,
        do: ["in #{tokens(prompt)} out #{tokens(totals.output)}"],
        else: []

    cache = if prompt > 0, do: ["cache #{div(totals.cache_read * 100, prompt)}%"], else: []
    tokens ++ cache ++ cost(totals) ++ context(vm)
  end

  # Truncate tenths so 999,999 formats as `999.9k`, never `1000.0k`.
  defp tokens(n) when n < 1_000, do: "#{n}"
  defp tokens(n) when n < 1_000_000, do: tenths(n, 1_000, "k")
  defp tokens(n) when n < 1_000_000_000, do: tenths(n, 1_000_000, "M")
  defp tokens(n) when n < 1_000_000_000_000, do: tenths(n, 1_000_000_000, "B")
  defp tokens(_n), do: ">999B"

  defp tenths(n, unit, suffix) do
    tenths = div(n * 10, unit)
    "#{div(tenths, 10)}.#{rem(tenths, 10)}#{suffix}"
  end

  defp cost(%{cost: nil, unknown: false}), do: []
  defp cost(%{cost: nil}), do: ["$?"]

  defp cost(%{cost: cost, unknown: unknown, list: list}),
    do: [if(unknown, do: "≥", else: "") <> dollars(cost) <> if(list, do: " list", else: "")]

  # Choose format from rounded value so 0.00999 is `$0.01` and 99,999.995 is `>$99999`.
  defp dollars(cost) do
    case {round(cost * 10_000), round(cost * 100)} do
      {small, _cents} when small < 100 -> "$" <> decimals(small, 10_000, 4)
      {_small, cents} when cents > 9_999_999 -> ">$99999"
      {_small, cents} -> "$" <> decimals(cents, 100, 2)
    end
  end

  defp decimals(n, unit, places),
    do:
      "#{div(n, unit)}.#{n |> rem(unit) |> Integer.to_string() |> String.pad_leading(places, "0")}"

  defp context(%ViewModel{model: model, context: context}) do
    case context_percent(context, model) do
      nil -> []
      percent when percent > 999 -> [{">999%", @bad}]
      percent when percent > 90 -> [{"#{percent}%", @bad}]
      percent when percent > 70 -> [{"#{percent}%", @warn}]
      percent -> ["#{percent}%"]
    end
  end

  # Require matching model so a stale window after `/model` is not shown.
  defp context_percent(%{model: model} = context, model)
       when is_integer(context.tokens) and is_integer(context.window),
       do: div((context.tokens + div(context.bytes, 4)) * 100, context.window)

  defp context_percent(_context, _model), do: nil

  defp run_state(nil), do: "idle"

  defp run_state(%{elapsed: ms}),
    do: "#{elem(@frames, rem(div(ms, @tick_ms), tuple_size(@frames)))} #{div(ms, 1000)}s"

  defp tilde(path), do: tilde(path, System.user_home())

  defp tilde(path, nil), do: path

  defp tilde(path, home) do
    case Path.relative_to(path, home) do
      "." -> "~"
      "/" <> _outside -> path
      relative -> "~/" <> relative
    end
  end

  defp clean(text), do: text |> String.replace_invalid("?") |> String.replace(~r/\p{C}/u, "?")
end
