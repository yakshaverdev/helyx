defmodule Helyx.TUI.Switch do
  @moduledoc false

  alias Helyx.Event
  alias Helyx.TUI.{Composer, Footer, Link, Question, ViewModel}
  require Link

  @enforce_keys [:task, :target]
  defstruct [:task, :target, down: nil, dropped: []]

  @type target :: :new | {:resume, String.t(), Path.t() | nil}

  @type down :: {:down, :stopped | :crashed} | nil
  @type t :: %__MODULE__{
          task: Task.t(),
          target: target(),
          down: down(),
          dropped: [Event.t()]
        }

  @spec bind(map(), Link.t(), String.t() | nil) :: map()
  def bind(state, session, info) do
    {snapshot, ref} = subscribe!(session, [])
    show(state, session, snapshot, ref, info)
  end

  # Reconnect passes `question` to preserve picker progress; switches pass nil.
  defp show(state, session, snapshot, ref, info, question \\ nil) do
    vm = ViewModel.subscribed(state.vm, snapshot, session.id)

    Question.sync(%{
      state
      | session: session,
        session_ref: ref,
        vm: if(info, do: ViewModel.info(vm, info), else: vm),
        busy: busy(snapshot.turn),
        scroll: nil,
        selection: nil,
        search: nil,
        question: question
    })
  end

  defp subscribe!(session, opts) do
    case Link.subscribe(session, opts) do
      {:ok, snapshot, ref} -> {snapshot, ref}
      {:error, :session_not_found} -> exit({:session_down, :session_not_found})
      {:error, reason} when Link.wire_error?(reason) -> exit({:connection_down, reason})
    end
  end

  @spec reconnect(map(), term()) :: map()
  def reconnect(%{switch: nil, reconnect: reconnect} = state, {:shutdown, {:closed, _}})
      when is_function(reconnect, 0) do
    case reconnect.() do
      {:ok, socket, ws} -> resubscribe(state, Link.reopen(state.session, socket, ws))
      {:error, text} -> exit({:connection_down, {:reconnect, text}})
    end
  end

  def reconnect(_state, reason), do: exit({:connection_down, reason})

  defp resubscribe(state, session) do
    case subscribe!(session, after: %{instance_id: state.vm.instance_id, seq: state.vm.seq}) do
      {{:replay, events}, sub} ->
        state = %{state | session: session, session_ref: sub}
        state = Enum.reduce(events, state, &apply_event(&2, &1))

        %{state | vm: ViewModel.info(state.vm, "reconnected")}

      {snapshot, sub} ->
        show(state, session, snapshot, sub, "reconnected", state.question)
    end
  end

  defp busy(nil), do: nil

  defp busy(%{elapsed_ms: elapsed}),
    do: %{started: System.monotonic_time(:millisecond) - elapsed, elapsed: elapsed}

  @spec start(map(), target(), down()) :: map()
  def start(state, target, down \\ nil) do
    opts = %{model: state.vm.model, cwd: state.cwd}
    old = state.session
    task = Task.async(fn -> run(target, old, opts, state.session_ref) end)
    %{state | switch: %__MODULE__{task: task, target: target, down: down}}
  end

  defp run(target, old, opts, sub) do
    cwd =
      case target do
        :new -> opts.cwd
        {:resume, _id, target_cwd} -> target_cwd
      end

    with {:ok, new} <- Link.open(old, target, opts),
         :ok <- Link.unsubscribe(old, sub),
         do: {:ok, new, cwd}
  end

  @spec down(map(), :stopped | :crashed) :: map()
  def down(%{switch: nil}, reason), do: exit({:session_down, reason})
  def down(state, reason), do: put_in(state.switch.down, {:down, reason})

  @spec apply_event(map(), Event.t()) :: map()
  def apply_event(state, event) do
    :ok = Link.ack(state.session, state.session_ref, event)
    event(Question.sync(%{state | vm: ViewModel.apply(state.vm, event)}), event)
  end

  # Buffer `queue_dropped` during a switch and apply only if the switch fails.
  defp event(%{switch: nil} = state, event),
    do: update_in(state.composer, &Composer.apply(&1, event))

  defp event(state, %Event{type: :queue_dropped} = event),
    do: update_in(state.switch.dropped, &[event | &1])

  defp event(state, _event), do: state

  @spec done(map(), {:ok, Link.t(), Path.t() | nil} | {:error, term()}) :: map()
  def done(%{switch: switch} = state, {:ok, session, cwd}) do
    info = if switch.target == :new, do: "new session", else: "resumed session"

    state =
      state
      |> Map.merge(%{switch: nil, cwd: cwd, location: Footer.location(cwd, nil), branch_ref: nil})
      |> bind(session, info)

    %{state | composer: Composer.end_recall(state.composer)}
  end

  def done(%{switch: switch} = state, {:error, reason}),
    do: failed(%{state | vm: ViewModel.info(state.vm, text(reason))}, switch.target, switch.down)

  defp failed(state, _target, nil), do: give_back(state)

  defp failed(_state, :new, {:down, reason}), do: exit({:session_down, reason})

  defp failed(state, _target, down), do: start(give_back(state), :new, down)

  defp give_back(%{switch: switch} = state),
    do: switch.dropped |> Enum.reverse() |> Enum.reduce(%{state | switch: nil}, &event(&2, &1))

  defp text(reason), do: "could not switch: " <> reason(reason)

  # Use fixed strings so notices never interpolate arbitrary error terms.
  defp reason(reason) when Link.wire_error?(reason), do: Link.error_text(reason)
  defp reason(:too_many_sessions), do: "too many sessions on the server"
  defp reason(:not_found), do: "no saved session with this id"
  defp reason({:start_failed, _text}), do: "the server could not open the session"
  defp reason({:unknown_provider, _id}), do: "the model has an unknown provider"
  defp reason({:invalid_model_ref, _ref}), do: "the model ref is not valid"
  defp reason(:text_too_large), do: "the model is over 4 MiB"
  defp reason(_other), do: "the session did not open"
end
