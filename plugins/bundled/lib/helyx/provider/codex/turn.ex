defmodule Helyx.Provider.Codex.Turn do
  @moduledoc false

  import Helyx.Provider.Codex.Wire, only: [open: 2, push: 2, reply: 3, rpc: 3, send_line: 2]

  alias Helyx.{HarnessIO, Message, ProviderError}
  alias Helyx.Provider.Codex
  alias Helyx.Provider.Codex.{Items, Program, Replay, State}

  def opened(%State{phase: {:compacting, _id, from}, fresh?: true} = state) do
    state = interrupted(push(reply(state, from, :ok), [HarnessIO.no_history(Codex.id())]))
    %{state | phase: :idle}
  end

  def opened(%State{phase: {:compacting, _id, _from}} = state),
    do: rpc(state, "thread/compact/start", %{threadId: state.thread})

  def opened(%State{phase: {:opening, id, from, prompt, history}, fresh?: true} = state),
    do: replay(%{state | fresh?: false}, id, from, prompt, history)

  def opened(%State{phase: {:opening, id, from, prompt, _history}} = state),
    do: start_turn(state, id, from, prompt)

  def answer("turn/start", %{"result" => %{"turn" => %{"id" => turn}}}, state) do
    phase = {:running, State.turn_id(state), turn, :model}
    send_interrupt(reply(%{state | phase: phase}, State.from(state), :ok))
  end

  def answer(
        "thread/inject_items",
        %{"result" => _},
        %State{phase: {:injecting, id, from, prompt}} = state
      ),
      do: start_turn(state, id, from, prompt)

  def answer(
        "thread/compact/start",
        %{"result" => _},
        %State{phase: {:compacting, id, from}} = state
      ),
      do: reply(%{state | phase: {:compacting, id, nil}}, from, :ok)

  def answer(
        "turn/interrupt",
        %{"id" => id, "error" => _} = response,
        %{interrupt: {:sent, from, id}} = state
      ),
      do: reply(%{state | interrupt: nil}, from, {:error, failure("turn/interrupt", response)})

  # `turn/completed` finishes the interrupt; ignore late or success responses to `turn/interrupt`.
  def answer("turn/interrupt", _response, state), do: state

  def answer(method, response, state),
    do: reply(State.clear_from(state), State.from(state), {:error, failure(method, response)})

  def failure(method, response) do
    text = Items.error_message(response) || "unexpected response"
    ProviderError.reason(Codex.id(), method, text, {:codex, method, ""})
  end

  def send_interrupt(
        %State{interrupt: {:pending, from}, phase: {:running, _id, turn, _mode}} = state
      ) do
    {rpc_id, state} = open(state, "turn/interrupt")

    send_line(state, %{
      id: rpc_id,
      method: "turn/interrupt",
      params: %{threadId: state.thread, turnId: turn}
    })

    %{state | interrupt: {:sent, from, rpc_id}}
  end

  def send_interrupt(state), do: state

  def interrupted(%State{interrupt: {:pending, from}} = state),
    do: reply(%{state | interrupt: nil}, from, :ok)

  def interrupted(%State{interrupt: {:sent, from, id}} = state),
    do: reply(%{state | interrupt: nil, due: Map.delete(state.due, id)}, from, :ok)

  def interrupted(state), do: state

  defp replay(state, id, from, prompt, history) do
    case Replay.items(history, Codex.id()) do
      {:error, reason} -> reply(state, from, {:error, reason})
      {:ok, items, cut} -> inject(state, id, from, prompt, items, cut)
    end
  end

  defp inject(state, id, from, prompt, [], cut),
    do: state |> push(Program.resume_events(state, cut)) |> start_turn(id, from, prompt)

  defp inject(state, id, from, prompt, items, cut) do
    state = push(state, Program.resume_events(state, cut))

    {rpc_id, state} =
      open(%{state | phase: {:injecting, id, from, prompt}}, "thread/inject_items")

    send_line(state, [
      ~s({"id":#{rpc_id},"method":"thread/inject_items","params":{"threadId":),
      JSON.encode!(state.thread),
      ~s(,"items":[),
      Enum.intersperse(items, ","),
      "]}}"
    ])

    state
  end

  defp start_turn(state, id, from, prompt) do
    input =
      for %Message{content: blocks} <- prompt,
          block <- blocks,
          text = Message.Content.render_block(block),
          text != "",
          do: %{type: "text", text: text}

    params = Map.merge(%{threadId: state.thread, input: input}, Program.turn_params(state))
    rpc(%{state | phase: {:starting, id, from}}, "turn/start", params)
  end
end
