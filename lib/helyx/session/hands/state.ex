defmodule Helyx.Session.Hands.Entry do
  @moduledoc false
  @enforce_keys [:task, :kind]
  defstruct [:task, :kind, :turn_id, :tool, handles: []]

  @type kind ::
          {:call, String.t()}
          | {:placed, String.t(), String.t()}
          | {:run, String.t()}
          | {:hook, term(), map()}
          | {:settle, reference()}
          | {:approval, String.t()}
          | :provider
          | {:source, module()}
          | {:server, pid(), reference()}

  @type t :: %__MODULE__{
          task: Task.t(),
          kind: kind(),
          turn_id: String.t() | nil,
          tool: module() | nil,
          handles: [term()]
        }
end

defmodule Helyx.Session.Hands.State do
  @moduledoc false

  alias Helyx.Session.Background
  alias Helyx.Session.Hands.Entry

  # release_ms and connect_ms are test seams.
  @enforce_keys [:core, :cwd, :background_dir, :session, :tools]

  @release_ms 20_000
  def release_ms, do: @release_ms

  defstruct [
    :core,
    :session_id,
    :cwd,
    :background_dir,
    :session,
    :tools,
    tasks: %{},
    hooks: %{},
    background: %Background{},
    unconfirmed: [],
    release_ms: @release_ms,
    connect_ms: 30_000
  ]

  def task(state, pid), do: find(state, &(&1.task.pid == pid))

  def tool_call(state, pid), do: find(state, &(&1.task.pid == pid and call?(&1.kind)))

  def holding(state, pid) do
    Enum.find(state.tasks, fn {_ref, entry} ->
      entry.task.pid == pid and entry.tool != nil
    end)
  end

  def live_runs(state, ref) do
    Enum.count(state.tasks, fn
      {^ref, _entry} -> false
      {_ref, %Entry{kind: {:placed, _call_id, _place}}} -> true
      {_ref, %Entry{kind: {:run, _id}}} -> true
      {_ref, %Entry{}} -> false
    end)
  end

  def live_runs(state), do: live_runs(state, nil)

  def put(state, ref, entry), do: %{state | tasks: Map.put(state.tasks, ref, entry)}

  def chain_call(state, pid) do
    with {_ref, entry} <- find(state, &(&1.task.pid == pid)),
         chain_id when chain_id != nil <- chain(entry),
         do: {entry.turn_id, chain_id}
  end

  def chain(%Entry{kind: {:call, call_id}}), do: call_id
  def chain(%Entry{kind: {:placed, call_id, _place}}), do: call_id
  def chain(%Entry{kind: {:approval, call_id}}), do: call_id
  def chain(%Entry{kind: {:settle, ref}}), do: {:settle, ref}
  def chain(%Entry{}), do: nil

  defp call?({:call, _call_id}), do: true
  defp call?({:placed, _call_id, _place}), do: true
  defp call?(_kind), do: false

  defp find(state, match?) do
    Enum.find(state.tasks, fn {_ref, entry} -> match?.(entry) end)
  end
end
