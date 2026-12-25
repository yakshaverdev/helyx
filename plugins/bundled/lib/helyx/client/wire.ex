defmodule Helyx.Client.Wire do
  @moduledoc """
  Shared WebSocket wire client for `helyx serve` over TCP. Used by the TUI,
  print mode, `serve`, `attach`, and `pair`.

  Performs the RFC 6455 HTTP/1.1 WebSocket upgrade directly over `:gen_tcp`
  and hands the raw socket plus `Helyx.Client.Wire.Reader` to the connection
  process.
  """

  alias Helyx.Client.Wire.{Reader, Writer}
  alias Helyx.Transport.WebSocket
  alias Helyx.Transport.WebSocket.Frame

  @ws_guid "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
  @max_head 64 * 8_192
  @head_chunk_flush 256
  @bad_upgrade "the reply to the upgrade is not a WebSocket upgrade"
  @upgrade_headers ~w(upgrade connection sec-websocket-accept sec-websocket-extensions sec-websocket-protocol)

  defguardp tchar?(c)
            when c in ?0..?9 or c in ?A..?Z or c in ?a..?z or
                   c in ~c"!#$%&'*+-.^_`|~"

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
  passive and owned by the caller, and the `Helyx.Client.Wire.Reader` state
  for frames after it. A failure up to the `101` reply, a close of the
  server, and the timeout give a text; the socket is closed on every error.
  No error holds the token.
  """
  @spec connect(:inet.ip_address(), :inet.port_number(), (-> binary()), pos_integer()) ::
          {:ok, :gen_tcp.socket(), Reader.t()} | {:error, error()}
  def connect(ip, port, token, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    tcp_opts = [
      :binary,
      active: false,
      packet: :raw,
      buffer: 65_536,
      send_timeout: timeout,
      send_timeout_close: true
    ]

    case :gen_tcp.connect(ip, port, tcp_opts, left(deadline)) do
      {:ok, socket} -> connected(socket, ip, port, token, timeout, deadline)
      {:error, reason} -> {:error, tcp_error_text(reason, timeout)}
    end
  end

  defp connected(socket, ip, port, token, timeout, deadline) do
    with {:ok, early} <- upgrade(socket, ip, port, timeout, deadline),
         {:ok, reader} <- handshake(socket, early, token, deadline, timeout) do
      {:ok, socket, reader}
    else
      {:error, reason} ->
        :gen_tcp.close(socket)
        {:error, reason}
    end
  end

  defp upgrade(socket, ip, port, timeout, deadline) do
    key = Base.encode64(:crypto.strong_rand_bytes(16))

    request = [
      "GET / HTTP/1.1\r\n",
      "Host: ",
      host(ip),
      ":",
      Integer.to_string(port),
      "\r\n",
      "Upgrade: websocket\r\n",
      "Connection: Upgrade\r\n",
      "Sec-WebSocket-Key: ",
      key,
      "\r\n",
      "Sec-WebSocket-Version: 13\r\n\r\n"
    ]

    with :ok <- send_upgrade(socket, request, timeout),
         {:ok, head, early} <- read_head(socket, deadline, timeout),
         :ok <- validate_upgrade(head, key),
         :ok <- check_deadline(deadline, timeout) do
      {:ok, early}
    end
  end

  defp send_upgrade(socket, request, timeout) do
    case :gen_tcp.send(socket, request) do
      :ok -> :ok
      {:error, reason} -> {:error, tcp_error_text(reason, timeout)}
    end
  end

  defp read_head(socket, deadline, timeout) do
    state = %{blocks: [], pending: [], pending_n: 0, total: 0, tail: "", status_checked?: false}
    recv_head(socket, state, deadline, timeout)
  end

  defp recv_head(socket, state, deadline, timeout) do
    case left(deadline) do
      0 ->
        {:error, "no welcome from the server in #{timeout} ms"}

      wait ->
        case :gen_tcp.recv(socket, 0, wait) do
          {:ok, data} -> consume_head(socket, state, data, deadline, timeout)
          {:error, reason} -> {:error, tcp_error_text(reason, timeout)}
        end
    end
  end

  defp consume_head(socket, state, data, deadline, timeout) do
    window = state.tail <> data
    base = state.total - byte_size(state.tail)

    case :binary.match(window, "\r\n\r\n") do
      {pos, 4} ->
        finish_head(state, data, base + pos)

      :nomatch ->
        continue_head(socket, state, data, window, base, deadline, timeout)
    end
  end

  defp finish_head(state, data, head_len) when head_len + 4 <= @max_head do
    full = flatten_head(state, data)
    head = binary_part(full, 0, head_len)
    early = binary_part(full, head_len + 4, byte_size(full) - head_len - 4)
    {:ok, head, early}
  end

  defp finish_head(_state, _data, _head_len), do: {:error, @bad_upgrade}

  defp continue_head(socket, state, data, window, base, deadline, timeout) do
    new_total = state.total + byte_size(data)

    if new_total >= @max_head do
      {:error, @bad_upgrade}
    else
      next_tail = :binary.copy(tail_bytes(window, 3))
      next_state = push_head_chunk(state, data, new_total, next_tail)

      case check_early_status(next_state, window, base, state.total) do
        {:ok, next_state} -> recv_head(socket, next_state, deadline, timeout)
        {:error, _} = error -> error
      end
    end
  end

  defp check_early_status(%{status_checked?: true} = state, _window, _base, _prev_total),
    do: {:ok, state}

  defp check_early_status(state, window, base, prev_total) do
    case :binary.match(window, "\r\n") do
      {pos, 2} ->
        full = flatten_head(state)

        with :ok <- parse_status(binary_part(full, 0, base + pos)) do
          {:ok, %{state | status_checked?: true}}
        end

      :nomatch ->
        check_status_prefix(state, prev_total)
    end
  end

  defp check_status_prefix(state, prev_total) when prev_total < 7 do
    full = flatten_head(state)
    len = min(byte_size(full), 7)

    if binary_part(full, 0, len) == binary_part("HTTP/1.", 0, len),
      do: {:ok, state},
      else: {:error, @bad_upgrade}
  end

  defp check_status_prefix(state, _prev_total), do: {:ok, state}

  defp flatten_head(state, extra \\ "") do
    IO.iodata_to_binary([Enum.reverse(state.blocks), Enum.reverse([extra | state.pending])])
  end

  defp push_head_chunk(%{pending_n: n} = state, data, total, tail)
       when n + 1 >= @head_chunk_flush do
    block = IO.iodata_to_binary(Enum.reverse([data | state.pending]))
    %{state | blocks: [block | state.blocks], pending: [], pending_n: 0, total: total, tail: tail}
  end

  defp push_head_chunk(state, data, total, tail) do
    %{
      state
      | pending: [data | state.pending],
        pending_n: state.pending_n + 1,
        total: total,
        tail: tail
    }
  end

  defp tail_bytes(bin, n) when byte_size(bin) <= n, do: bin
  defp tail_bytes(bin, n), do: binary_part(bin, byte_size(bin) - n, n)

  defp validate_upgrade(head, key) do
    case String.split(head, "\r\n") do
      [status_line | header_lines] ->
        with :ok <- parse_status(status_line),
             {:ok, headers} <- parse_headers(header_lines) do
          check_upgrade_headers(headers, key)
        end

      _other ->
        {:error, @bad_upgrade}
    end
  end

  defp parse_status(<<"HTTP/1.", version, " ", code::binary-size(3), rest::binary>>)
       when version in [?0, ?1] and (rest == "" or binary_part(rest, 0, 1) == " ") do
    if :binary.match(rest, ["\r", "\n", <<0>>]) == :nomatch,
      do: parse_status_code(version, code),
      else: {:error, @bad_upgrade}
  end

  defp parse_status(_line), do: {:error, @bad_upgrade}

  defp parse_status_code(?1, "101"), do: :ok
  defp parse_status_code(?0, "101"), do: {:error, @bad_upgrade}

  defp parse_status_code(_version, code) do
    case Integer.parse(code) do
      {status, ""} when status in 100..599 -> {:error, "the upgrade got HTTP #{status}"}
      _other -> {:error, @bad_upgrade}
    end
  end

  defp parse_headers(lines) do
    Enum.reduce_while(lines, {:ok, %{}}, fn line, {:ok, acc} ->
      case parse_header(line) do
        {:keep, key, val} -> {:cont, {:ok, Map.update(acc, key, [val], &[val | &1])}}
        :ignore -> {:cont, {:ok, acc}}
        :error -> {:halt, {:error, @bad_upgrade}}
      end
    end)
  end

  defp parse_header(line) do
    with [name, value] when name != "" <- String.split(line, ":", parts: 2),
         true <- valid_header_name?(name),
         :nomatch <- :binary.match(value, ["\r", "\n", <<0>>]) do
      key = String.downcase(name, :ascii)
      if key in @upgrade_headers, do: {:keep, key, trim_ows(value)}, else: :ignore
    else
      _other -> :error
    end
  end

  defp valid_header_name?(<<c, rest::binary>>) when tchar?(c), do: valid_header_name_rest?(rest)
  defp valid_header_name?(_other), do: false

  defp valid_header_name_rest?(<<>>), do: true

  defp valid_header_name_rest?(<<c, rest::binary>>) when tchar?(c),
    do: valid_header_name_rest?(rest)

  defp valid_header_name_rest?(_other), do: false

  defp trim_ows(bin), do: bin |> trim_leading_ows() |> trim_trailing_ows()

  defp trim_leading_ows(<<c, rest::binary>>) when c in [?\s, ?\t], do: trim_leading_ows(rest)
  defp trim_leading_ows(bin), do: bin

  defp trim_trailing_ows(<<>>), do: <<>>

  defp trim_trailing_ows(bin) do
    last = byte_size(bin) - 1

    if :binary.at(bin, last) in [?\s, ?\t],
      do: trim_trailing_ows(binary_part(bin, 0, last)),
      else: bin
  end

  defp check_upgrade_headers(headers, key) do
    expected_accept = Base.encode64(:crypto.hash(:sha, key <> @ws_guid))

    upgrade_ok? =
      case Map.get(headers, "upgrade") do
        [val] -> String.downcase(val, :ascii) == "websocket"
        _other -> false
      end

    connection_ok? = has_token?(Map.get(headers, "connection", []), "upgrade")
    accept_ok? = Map.get(headers, "sec-websocket-accept") == [expected_accept]

    no_unrequested? =
      not Map.has_key?(headers, "sec-websocket-extensions") and
        not Map.has_key?(headers, "sec-websocket-protocol")

    if upgrade_ok? and connection_ok? and accept_ok? and no_unrequested?,
      do: :ok,
      else: {:error, @bad_upgrade}
  end

  defp has_token?(values, target) do
    Enum.any?(values, fn value ->
      value
      |> String.split(",")
      |> Enum.any?(fn part -> part |> trim_ows() |> String.downcase(:ascii) == target end)
    end)
  end

  defp handshake(socket, early, token, deadline, timeout) do
    reader = Reader.new(Reader.handshake_max_frame())

    with {:ok, reader, queue} <- early(reader, early),
         {:ok, nonce, reader, queue} <- challenge(socket, reader, queue, deadline, timeout),
         :ok <- check_deadline(deadline, timeout),
         :ok <- send_frame(socket, hello(nonce, token), timeout),
         {:ok, reader, queue} <- welcome(socket, reader, queue, deadline, timeout),
         :ok <- settle(queue),
         :ok <- check_deadline(deadline, timeout) do
      {:ok, Reader.set_max_frame(reader, Frame.max_server_frame())}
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
      {:error, reason} -> {:error, tcp_error_text(reason, timeout)}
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

  defp send_frame(socket, frame, timeout) do
    bytes = Writer.encode_frame({:text, JSON.encode!(frame)})

    case :gen_tcp.send(socket, bytes) do
      :ok -> :ok
      {:error, reason} -> {:error, tcp_error_text(reason, timeout)}
    end
  end

  # Re-check remaining time before each read and after buffered steps so work cannot bypass the deadline.
  defp left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp check_deadline(deadline, timeout) do
    if left(deadline) == 0,
      do: {:error, "no welcome from the server in #{timeout} ms"},
      else: :ok
  end

  defp host(ip) when tuple_size(ip) == 4, do: ip |> :inet.ntoa() |> to_string()
  defp host(ip), do: "[" <> (ip |> :inet.ntoa() |> to_string()) <> "]"

  defp close_text(nil), do: "the server closed the connection"
  defp close_text(code), do: "the server closed the connection with #{code}"

  defp tcp_error_text(:timeout, timeout), do: "no welcome from the server in #{timeout} ms"
  defp tcp_error_text(:closed, _timeout), do: "the server closed the connection"
  defp tcp_error_text(reason, _timeout), do: to_string(:inet.format_error(reason))
end
