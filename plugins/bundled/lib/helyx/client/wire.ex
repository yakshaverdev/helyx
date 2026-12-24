defmodule Helyx.Client.Wire do
  @moduledoc """
  Shared WebSocket wire client for `helyx serve` over TCP. Used by the TUI,
  print mode, `serve`, `attach`, and `pair`.

  Mint upgrades the connection and encodes and decodes the WebSocket frames
  (`Mint.WebSocket`); the socket stays a raw `:gen_tcp` socket that the
  connection process reads and the writer process writes.
  """

  alias Helyx.Client.Wire.Reader
  alias Helyx.Transport.WebSocket
  alias Helyx.Transport.WebSocket.Frame

  # Mint.WebSocket opaque types cause false-positive unmatched-branch warnings in these functions.
  @dialyzer {:nowarn_function, [reply: 5, recv_reply: 6]}

  @max_head 64 * 8_192

  @typedoc """
  `{:refused, server_protocol}` for a server of another protocol, `:broken`
  for a frame that the handshake does not allow, or a text: the server
  cannot be reached yet or closed the connection.
  """
  @type error :: {:refused, non_neg_integer()} | :broken | String.t()

  @longest_id Integer.to_string(2 ** 64 - 1)
  # Worst-case 6x JSON escaping plus frame overhead and seq.
  @max_carried div(Frame.max_request() - 2_048, 6)

  @doc """
  Whether the frame of a request of `op` with `params` fits the request
  bound of the server (`Helyx.Transport.WebSocket.Frame.max_request/0`),
  over which the server closes the connection (`1009`/`4413`). Requests
  exceeding the bound are refused before sending.
  """
  @spec fits?(String.t(), map()) :: boolean()
  def fits?(op, params) do
    frame = %{"type" => "req", "id" => @longest_id, "op" => op, "params" => params}
    IO.iodata_length(JSON.encode_to_iodata!(frame)) <= Frame.max_request()
  end

  @doc "Whether a frame of the wire client can carry the server string `s`, a sub id of an ack."
  defguard carries?(s) when byte_size(s) <= @max_carried

  @wire_errors ~w(timeout busy closed failed too_large forbidden too_many_records
                  too_many_projects unknown_project unknown_token too_many_schedules
                  unknown_schedule)a

  @doc "Whether `reason` is a wire-level error code."
  defguard wire_error?(reason) when reason in @wire_errors

  @doc "Human-readable text for a wire-level error code (at most 27 bytes)."
  @spec error_text(atom()) :: String.t()
  def error_text(:timeout), do: "no answer from the server"
  def error_text(:busy), do: "too many requests wait"
  def error_text(:closed), do: "no connection to the server"
  def error_text(:failed), do: "the server failed"
  def error_text(:too_large), do: "over the request bound"
  def error_text(:forbidden), do: "not allowed for this user"
  def error_text(:too_many_records), do: "too many sessions of a user"
  def error_text(:too_many_projects), do: "too many projects"
  def error_text(:unknown_project), do: "no such project"
  def error_text(:unknown_token), do: "no such token"
  def error_text(:too_many_schedules), do: "too many schedules"
  def error_text(:unknown_schedule), do: "no such schedule"

  @doc "Human-readable text for a wire connection termination reason."
  @spec down_text(term()) :: String.t()
  def down_text({:shutdown, :broken}), do: "the server broke the wire contract"
  def down_text({:shutdown, {:closed, 4408}}), do: "the server closed a slow connection"
  def down_text({:shutdown, {:closed, _code}}), do: "the server closed the connection"

  def down_text(reason) when wire_error?(reason),
    do: "could not subscribe to the session: " <> error_text(reason)

  def down_text({:reconnect, text}), do: "lost the connection to the server: " <> text
  def down_text(_reason), do: "the connection to the server ended"

  @doc """
  Connects to the server at `ip` and `port`, upgrades the connection, and
  passes the handshake with the proof of the token that `token` returns,
  all within `timeout` milliseconds. Returns the socket after `welcome`,
  passive and owned by the caller, and the WebSocket state that the caller
  keeps for the frames after it. A failure up to the `101` reply, a close
  of the server, and the timeout give a text; the socket is closed on every
  error. No error holds the token.
  """
  @spec connect(:inet.ip_address(), :inet.port_number(), (-> binary()), pos_integer()) ::
          {:ok, :gen_tcp.socket(), term()} | {:error, error()}
  def connect(ip, port, token, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    opts = [
      protocols: [:http1],
      mode: :passive,
      hostname: host(ip),
      case_sensitive_headers: true,
      max_header_list_size: @max_head,
      transport_opts: [timeout: left(deadline), send_timeout: timeout]
    ]

    case Mint.HTTP.connect(:http, ip, port, opts) do
      {:ok, conn} -> connected(conn, token, timeout, deadline)
      {:error, error} -> {:error, error_text(error, timeout)}
    end
  end

  defp connected(conn, token, timeout, deadline) do
    with {:ok, conn, ref} <- upgrade(conn, timeout),
         {:ok, conn, status, headers, early} <- reply(conn, ref, deadline, timeout),
         {:ok, conn, ws} <- websocket(conn, ref, status, headers) do
      socket = Mint.HTTP.get_socket(conn)
      :ok = :inet.setopts(socket, active: false, packet: :raw)

      case handshake(socket, ws, early, token, deadline, timeout) do
        {:ok, ws} ->
          {:ok, socket, ws}

        {:error, reason} ->
          :gen_tcp.close(socket)
          {:error, reason}
      end
    else
      {:error, conn, text} ->
        Mint.HTTP.close(conn)
        {:error, text}
    end
  end

  defp upgrade(conn, timeout) do
    case Mint.WebSocket.upgrade(:ws, conn, "/", []) do
      {:ok, conn, ref} -> {:ok, conn, ref}
      {:error, conn, error} -> {:error, conn, error_text(error, timeout)}
    end
  end

  defp reply(conn, ref, deadline, timeout, acc \\ {nil, [], []}) do
    case left(deadline) do
      0 -> {:error, conn, "no welcome from the server in #{timeout} ms"}
      wait -> recv_reply(conn, ref, deadline, timeout, acc, wait)
    end
  end

  defp recv_reply(conn, ref, deadline, timeout, acc, wait) do
    case Mint.WebSocket.recv(conn, 0, wait) do
      {:ok, conn, responses} ->
        reply_responses(conn, ref, deadline, timeout, acc, responses)

      {:error, conn, error, responses} ->
        case responses(conn, responses, ref, acc) do
          {:ok, _acc} -> {:error, conn, error_text(error, timeout)}
          {:done, status, headers, early} -> {:ok, conn, status, headers, early}
          {:error, conn, text} -> {:error, conn, text}
        end
    end
  end

  defp reply_responses(conn, ref, deadline, timeout, acc, responses) do
    case responses(conn, responses, ref, acc) do
      {:ok, acc} -> reply(conn, ref, deadline, timeout, acc)
      {:done, status, headers, early} -> {:ok, conn, status, headers, early}
      {:error, conn, text} -> {:error, conn, text}
    end
  end

  defp responses(_conn, [], _ref, acc), do: {:ok, acc}

  defp responses(conn, [{:status, ref, 101} | rest], ref, {_status, headers, early}),
    do: responses(conn, rest, ref, {101, headers, early})

  defp responses(conn, [{:status, ref, status} | _rest], ref, _acc),
    do: {:error, conn, "the upgrade got HTTP #{status}"}

  defp responses(conn, [{:headers, ref, headers} | rest], ref, {status, _old, early}),
    do: responses(conn, rest, ref, {status, headers, early})

  defp responses(conn, [{:data, ref, data} | rest], ref, {status, headers, early}),
    do: responses(conn, rest, ref, {status, headers, [early, data]})

  defp responses(_conn, [{:done, ref} | _rest], ref, {101, headers, early}),
    do: {:done, 101, headers, IO.iodata_to_binary(early)}

  defp responses(conn, [{:done, ref} | _rest], ref, _acc),
    do: {:error, conn, "the reply to the upgrade is not a WebSocket upgrade"}

  defp responses(conn, [_other | rest], ref, acc), do: responses(conn, rest, ref, acc)

  @spec websocket(Mint.HTTP.t(), reference(), 101, Mint.Types.headers()) ::
          {:ok, Mint.HTTP.t(), Mint.WebSocket.t()}
          | {:error, Mint.HTTP.t(), String.t()}
  defp websocket(conn, ref, 101, headers) do
    # Use the 4-arity form so Dialyzer sees Mint.WebSocket.new/4's opaque `t()` spec
    # (`:mode` only affects `Mint.WebSocket.stream/2`, which we never call).
    case Mint.WebSocket.new(conn, ref, 101, headers) do
      {:ok, conn, ws} ->
        {:ok, conn, ws}

      {:error, conn, _error} ->
        {:error, conn, "the reply to the upgrade is not a WebSocket upgrade"}
    end
  end

  defp handshake(socket, ws, early, token, deadline, timeout) do
    reader = Reader.new(Reader.handshake_max_frame())

    with {:ok, reader, queue} <- early(reader, early),
         {:ok, nonce, reader, queue} <- challenge(socket, reader, queue, deadline, timeout),
         {:ok, ws} <- send_frame(socket, ws, hello(nonce, token), timeout),
         {:ok, reader, queue} <- welcome(socket, reader, queue, deadline, timeout),
         :ok <- settle(queue) do
      {:ok, {ws, Reader.set_max_frame(reader, Frame.max_server_frame())}}
    end
  end

  defp settle([]), do: :ok
  defp settle([{:ping, _data} | rest]), do: settle(rest)
  defp settle([{:close, code, _reason} | _rest]), do: {:error, close_text(code)}
  defp settle([_text_or_broken | _rest]), do: {:error, :broken}

  defp early(reader, ""), do: {:ok, reader, []}

  defp early(reader, bytes) do
    case Reader.read(reader, bytes) do
      {:ok, messages, reader} -> {:ok, reader, messages}
      {:partial, messages, reader} -> {:ok, reader, messages ++ [:broken]}
      :broken -> {:error, :broken}
    end
  end

  defp text(socket, reader, queue, deadline, timeout) do
    case next(socket, reader, queue, deadline, timeout) do
      {:ok, {:text, text}, reader, queue} ->
        case Frame.decode(text, :outbound) do
          {:frame, frame} -> {:ok, frame, reader, queue}
          _ -> {:error, :broken}
        end

      {:ok, {:ping, _data}, reader, queue} ->
        text(socket, reader, queue, deadline, timeout)

      {:ok, {:close, code, _reason}, _reader, _queue} ->
        {:error, close_text(code)}

      {:error, _} = error ->
        error
    end
  end

  defp next(_socket, _reader, [:broken | _rest], _deadline, _timeout), do: {:error, :broken}

  defp next(_socket, reader, [message | rest], _deadline, _timeout),
    do: {:ok, message, reader, rest}

  defp next(socket, reader, [], deadline, timeout) do
    case left(deadline) do
      0 -> {:error, "no welcome from the server in #{timeout} ms"}
      wait -> recv_next(socket, reader, deadline, timeout, wait)
    end
  end

  defp recv_next(socket, reader, deadline, timeout, wait) do
    case :gen_tcp.recv(socket, 0, wait) do
      {:ok, data} -> next_read(socket, reader, data, deadline, timeout)
      {:error, reason} -> {:error, error_text(%Mint.TransportError{reason: reason}, timeout)}
    end
  end

  defp next_read(socket, reader, data, deadline, timeout) do
    case Reader.read(reader, data) do
      {:ok, [], reader} ->
        next(socket, reader, [], deadline, timeout)

      {:ok, messages, reader} ->
        next(socket, reader, messages, deadline, timeout)

      {:partial, messages, reader} ->
        next(socket, reader, messages ++ [:broken], deadline, timeout)

      :broken ->
        {:error, :broken}
    end
  end

  defp challenge(socket, reader, queue, deadline, timeout) do
    case text(socket, reader, queue, deadline, timeout) do
      {:ok, %{"type" => "challenge", "nonce" => nonce}, reader, queue} when is_binary(nonce) ->
        case Base.decode64(nonce) do
          {:ok, <<_::binary-size(32)>> = bytes} -> {:ok, bytes, reader, queue}
          _ -> {:error, :broken}
        end

      {:ok, _other, _reader, _queue} ->
        {:error, :broken}

      {:error, _} = error ->
        error
    end
  end

  defp hello(nonce, token) do
    proof = :crypto.mac(:hmac, :sha256, :crypto.hash(:sha256, token.()), nonce)
    %{"type" => "hello", "protocol" => WebSocket.protocol(), "proof" => Base.encode64(proof)}
  end

  defp welcome(socket, reader, queue, deadline, timeout) do
    protocol = WebSocket.protocol()

    case text(socket, reader, queue, deadline, timeout) do
      {:ok, %{"type" => "welcome", "protocol" => ^protocol} = frame, reader, queue} ->
        if valid_extensions?(Map.get(frame, "extensions")),
          do: {:ok, reader, queue},
          else: {:error, :broken}

      {:ok, %{"type" => "refused", "code" => "protocol", "server_protocol" => server}, _reader,
       _queue}
      when is_integer(server) and server >= 0 and server != protocol ->
        {:error, {:refused, server}}

      {:ok, _other, _reader, _queue} ->
        {:error, :broken}

      {:error, _} = error ->
        error
    end
  end

  defp valid_extensions?(nil), do: true

  defp valid_extensions?(list) when is_list(list) and length(list) <= 64 do
    Enum.all?(list, &(is_binary(&1) and Regex.match?(~r/\A[a-z0-9_]{1,64}\z/, &1)))
  end

  defp valid_extensions?(_other), do: false

  defp send_frame(socket, ws, frame, timeout) do
    case Mint.WebSocket.encode(ws, {:text, JSON.encode!(frame)}) do
      {:ok, ws, bytes} ->
        case :gen_tcp.send(socket, bytes) do
          :ok -> {:ok, ws}
          {:error, reason} -> {:error, error_text(%Mint.TransportError{reason: reason}, timeout)}
        end

      {:error, _ws, _reason} ->
        {:error, :broken}
    end
  end

  # Re-check remaining time before each read so buffered bytes cannot exceed the deadline.
  defp left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp host(ip) when tuple_size(ip) == 4, do: ip |> :inet.ntoa() |> to_string()
  defp host(ip), do: "[" <> (ip |> :inet.ntoa() |> to_string()) <> "]"

  defp close_text(nil), do: "the server closed the connection"
  defp close_text(code), do: "the server closed the connection with #{code}"

  defp error_text(%Mint.TransportError{reason: :timeout}, timeout),
    do: "no welcome from the server in #{timeout} ms"

  defp error_text(%Mint.TransportError{reason: :closed}, _timeout),
    do: "the server closed the connection"

  defp error_text(%Mint.TransportError{reason: reason}, _timeout),
    do: to_string(:inet.format_error(reason))

  defp error_text(_error, _timeout),
    do: "the reply to the upgrade is not a WebSocket upgrade"
end
