defmodule Helyx.Session.Totals do
  @moduledoc """
  Session usage totals and context state carried in snapshots and updated
  incrementally by clients as messages arrive.

  The four token sums accumulate every non-nil usage. `cost` sums known costs
  (`nil` when none are known); `unknown` is set when any usage has `cost: nil`,
  and `list` when any known cost is a list price. The context state tracks the
  estimate from the last usage with an integer `context_tokens` (`nil` before
  one).
  """

  alias Helyx.Message

  defstruct input: 0,
            output: 0,
            cache_read: 0,
            cache_write: 0,
            cost: nil,
            unknown: false,
            list: false

  @type t :: %__MODULE__{
          input: non_neg_integer(),
          output: non_neg_integer(),
          cache_read: non_neg_integer(),
          cache_write: non_neg_integer(),
          cost: number() | nil,
          unknown: boolean(),
          list: boolean()
        }

  @typedoc "The last compaction of `of/2`: the id of the message before it, and its `tokens_after`."
  @type compaction :: {String.t(), non_neg_integer() | nil}

  @type context :: %{
          tokens: non_neg_integer() | nil,
          window: pos_integer() | nil,
          model: String.t() | nil,
          bytes: non_neg_integer()
        }

  @doc """
  The totals and the context state of `messages`, oldest first. `compacted`
  is the last compaction of the session: the id of the message before it
  and its `tokens_after`, applied after that message with `compacted/2`.
  """
  @spec of([Message.t()], compaction() | nil) :: {t(), context() | nil}
  def of(messages, compacted \\ nil) do
    Enum.reduce(messages, {%__MODULE__{}, nil}, fn m, {t, c} ->
      {add(t, m), c |> context(m) |> compacted_at(m, compacted)}
    end)
  end

  defp compacted_at(context, %Message{id: id}, {id, tokens_after}),
    do: compacted(context, tokens_after)

  defp compacted_at(context, _message, _compacted), do: context

  @doc """
  Adds the usage of `message` to the totals. A nil usage adds nothing. A
  cost that is not known sets `unknown` and keeps the known sum, unlike
  `Helyx.Usage.add/2`.
  """
  @spec add(t(), Message.t()) :: t()
  def add(totals, %Message{usage: %Helyx.Usage{} = usage}) do
    add_cost(
      %{
        totals
        | input: totals.input + usage.input,
          output: totals.output + usage.output,
          cache_read: totals.cache_read + usage.cache_read,
          cache_write: totals.cache_write + usage.cache_write
      },
      usage
    )
  end

  def add(totals, %Message{}), do: totals

  @doc """
  Adds `message` to the context state. A usage with integer
  `context_tokens` starts a new estimate: they hold its own message.
  Another message, also one whose usage has nil `context_tokens`, adds its
  bytes; a tool call counts its name and its JSON arguments.
  """
  @spec context(context() | nil, Message.t()) :: context() | nil
  def context(_context, %Message{usage: %Helyx.Usage{context_tokens: n} = usage, model: model})
      when is_integer(n),
      do: %{tokens: n, window: usage.context_window, model: model, bytes: 0}

  def context(nil, %Message{}), do: nil

  def context(context, %Message{} = message),
    do: %{context | bytes: context.bytes + Message.bytes(message)}

  @doc """
  The context state after a compaction: the tokens become `tokens_after`
  with no bytes after them, nil when it is unknown, and the window and the
  model stay. With no estimate it stays nil.
  """
  @spec compacted(context() | nil, non_neg_integer() | nil) :: context() | nil
  def compacted(nil, _tokens_after), do: nil
  def compacted(context, tokens_after), do: %{context | tokens: tokens_after, bytes: 0}

  defp add_cost(totals, %{cost: nil}), do: %{totals | unknown: true}

  defp add_cost(totals, %{cost: cost, cost_kind: kind}),
    do: %{totals | cost: (totals.cost || 0) + cost, list: totals.list or kind == :list}
end
