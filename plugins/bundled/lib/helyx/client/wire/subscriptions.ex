defmodule Helyx.Client.Wire.Subscriptions do
  @moduledoc false

  require Helyx.Client.Wire, as: Wire

  alias Helyx.Event

  defstruct subs: %{}, acks: %{}

  @type kind :: :live | :dropped
  @type t :: %__MODULE__{
          subs: %{String.t() => kind()},
          acks: %{String.t() => non_neg_integer()}
        }

  @doc false
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc false
  @spec live?(t(), String.t()) :: boolean()
  def live?(%__MODULE__{subs: subs}, sub), do: subs[sub] == :live

  defp known?(%__MODULE__{subs: subs}, sub), do: Map.has_key?(subs, sub)

  @doc false
  @spec ack(t(), String.t(), non_neg_integer()) :: t()
  def ack(state, sub, seq) do
    if live?(state, sub), do: put_in(state.acks[sub], seq), else: state
  end

  @doc false
  @spec take_acks(t()) :: {[map()], t()}
  def take_acks(state) do
    acks =
      for {sub, seq} <- state.acks,
          live?(state, sub) and Wire.carries?(sub),
          do: %{"type" => "ack", "sub" => sub, "seq" => seq}

    {acks, %{state | acks: %{}}}
  end

  @doc false
  @spec event(t(), pid(), String.t(), term()) :: {:ok, t()} | :broken
  def event(state, owner, sub, {:ok, %Event{} = event}) do
    cond do
      not known?(state, sub) ->
        :broken

      live?(state, sub) ->
        send(owner, {:helyx_event, sub, event})
        {:ok, state}

      true ->
        {:ok, state}
    end
  end

  def event(state, _owner, sub, {:ok, nil}),
    do: if(known?(state, sub), do: {:ok, state}, else: :broken)

  def event(_state, _owner, _sub, :error), do: :broken

  @doc false
  @spec ended(t(), pid(), String.t(), String.t()) :: {:ok, t()} | :broken
  def ended(state, owner, sub, reason) when reason in ["stopped", "crashed"] do
    if known?(state, sub) do
      if live?(state, sub),
        do: send(owner, {:helyx_end, sub, String.to_existing_atom(reason)})

      {:ok, %{state | subs: Map.delete(state.subs, sub)}}
    else
      :broken
    end
  end

  @doc false
  # Keep `:live` until the unsubscribe reply so late events still ack; drop oversized sub IDs locally.
  @spec detach(t(), String.t()) ::
          {:ok, {:unsub, String.t()}} | {:dropped, t()} | {:error, :unknown_sub}
  def detach(state, sub) do
    cond do
      not live?(state, sub) -> {:error, :unknown_sub}
      Wire.carries?(sub) -> {:ok, {:unsub, sub}}
      true -> {:dropped, dropped(state, sub)}
    end
  end

  @doc false
  # Duplicate sub IDs break the contract; late subscribe replies are dropped.
  @spec reply(t(), term(), term(), term()) ::
          {:next, t()} | {:detached | :dropped, t()} | :broken
  def reply(%__MODULE__{subs: subs}, _caller, "subscribe", {:ok, _snapshot_or_replay, sub})
      when is_map_key(subs, sub),
      do: :broken

  def reply(state, :late, "subscribe", _result), do: {:next, state}

  def reply(state, _caller, "subscribe", {:ok, _snapshot_or_replay, sub}),
    do: {:next, subscribed(state, sub, :live)}

  def reply(state, :late, {:unsub, sub}, _result), do: {:detached, detached(state, sub)}

  def reply(state, {_from, _timer}, {:unsub, sub}, _result),
    do: {:next, detached(state, sub)}

  def reply(state, _caller, _op, _result), do: {:next, state}

  defp subscribed(state, sub, kind), do: %{state | subs: Map.put(state.subs, sub, kind)}

  defp dropped(state, sub), do: subscribed(state, sub, :dropped)

  defp detached(state, sub), do: %{state | subs: Map.delete(state.subs, sub)}
end
