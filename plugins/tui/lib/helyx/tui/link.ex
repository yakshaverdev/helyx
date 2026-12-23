defmodule Helyx.TUI.Link do
  @moduledoc false

  alias Helyx.Client.Wire
  alias Helyx.Client.Wire.Connection
  alias Helyx.Sessions.Summary

  require Wire

  @enforce_keys [:conn, :id]
  defstruct @enforce_keys

  @type t :: %__MODULE__{conn: pid(), id: String.t()}

  @max_text_bytes Helyx.Session.max_text_bytes()

  defguard wire_error?(reason) when Wire.wire_error?(reason)

  defdelegate error_text(reason), to: Wire

  @spec own(t()) :: t()
  def own(%__MODULE__{conn: conn} = session) do
    _ref = Connection.take(conn)
    session
  end

  @spec subscribe(t(), keyword()) ::
          {:ok, Helyx.Session.Snapshot.t() | {:replay, [Helyx.Event.t()]}, String.t()}
          | {:error, term()}
  def subscribe(%__MODULE__{conn: conn, id: id}, opts), do: Connection.subscribe(conn, id, opts)

  @spec reopen(t(), :gen_tcp.socket(), term()) :: t()
  def reopen(%__MODULE__{} = session, socket, ws) do
    {:ok, conn, _ref} = Connection.open(socket, ws)
    %{session | conn: conn}
  end

  @spec ack(t(), String.t(), Helyx.Event.t()) :: :ok
  def ack(%__MODULE__{conn: conn}, sub, event), do: Connection.ack(conn, sub, event)

  @spec send_text(t(), String.t(), boolean()) :: :ok | {:reject, String.t()}
  def send_text(session, text, follow_up?) do
    result =
      cond do
        byte_size(text) > @max_text_bytes -> {:error, :text_too_large}
        follow_up? -> Connection.follow_up(session.conn, session.id, text)
        true -> Connection.steer(session.conn, session.id, text)
      end

    with {:error, reason} <- result, do: {:reject, not_sent(reason)}
  end

  defp not_sent(:queue_full), do: "not sent: the queue is full"
  defp not_sent(:text_too_large), do: "not sent: over 4 MiB"
  defp not_sent(:too_large), do: "not sent: over 25 MiB of wire text"
  defp not_sent(:session_not_found), do: "not sent: the session ended"
  defp not_sent(reason) when wire_error?(reason), do: error_text(reason)

  @spec abort_async(t()) :: {:ok, pid()}
  def abort_async(%__MODULE__{conn: conn, id: id}) do
    tui = self()

    Task.start(fn ->
      with {:error, reason} when wire_error?(reason) <- Connection.abort(conn, id),
           do: send(tui, {__MODULE__, :abort, error_text(reason)})
    end)
  end

  @spec set_model(t(), String.t()) :: :ok | {:error, term()}
  def set_model(%__MODULE__{}, ref) when byte_size(ref) > @max_text_bytes,
    do: {:error, {:invalid_model_ref, ref}}

  def set_model(%__MODULE__{conn: conn, id: id}, ref), do: Connection.set_model(conn, id, ref)

  @spec compact(t(), String.t()) :: :ok | {:error, term()}
  def compact(%__MODULE__{}, text) when byte_size(text) > @max_text_bytes,
    do: {:error, :text_too_large}

  def compact(%__MODULE__{conn: conn, id: id}, text), do: Connection.compact(conn, id, text)

  @spec answer(t(), String.t(), map()) :: :ok | {:error, term()}
  def answer(%__MODULE__{conn: conn, id: id}, ask_id, answer),
    do: Connection.answer(conn, id, ask_id, answer)

  # Cap model before sending so an oversized server model string cannot trip the 4413 wire bound.
  @spec open(t(), :new | {:resume, String.t(), Path.t() | nil}, map()) ::
          {:ok, t()} | {:error, term()}
  def open(%__MODULE__{}, :new, %{model: model}) when byte_size(model) > @max_text_bytes,
    do: {:error, :text_too_large}

  def open(%__MODULE__{conn: conn}, target, opts) do
    result =
      case target do
        :new ->
          start_opts =
            Enum.reject([model: opts.model, cwd: opts.cwd], fn {_k, v} -> is_nil(v) end)

          Connection.start(conn, start_opts)

        {:resume, id, _cwd} ->
          Connection.resume(conn, id: id)
      end

    with {:ok, id} <- result, do: {:ok, %__MODULE__{conn: conn, id: id}}
  end

  # Detach rather than stop so the session stays alive for other clients or later resume.
  @spec unsubscribe(t(), String.t()) :: :ok | {:error, term()}
  def unsubscribe(%__MODULE__{conn: conn}, sub) do
    case Connection.unsubscribe(conn, sub) do
      {:error, reason} when wire_error?(reason) -> {:error, reason}
      _detached_or_gone -> :ok
    end
  end

  @spec saved(t(), Path.t() | nil) :: {:ok, [Summary.t()]} | {:error, atom()}
  def saved(%__MODULE__{conn: conn}, cwd) do
    opts = if cwd, do: [cwd: cwd, limit: 256], else: [limit: 256]

    with {:ok, items, _next} <- Connection.list_saved(conn, opts),
         do: {:ok, items}
  end

  defdelegate down_text(reason), to: Wire
end
