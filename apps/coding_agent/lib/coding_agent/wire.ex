defmodule CodingAgent.Wire do
  @moduledoc """
  Blocking WebSocket wire client for `helyx serve` over TCP. Used by
  `CodingAgent.Attach`, `CodingAgent.Serve` (second-start probe),
  `CodingAgent.CLI.Pair`, `CodingAgent`, and `CodingAgent.Print`.
  """

  alias Helyx.Transport.WebSocket
  alias Helyx.Transport.WebSocket.{Bounds, Frame, Ops}

  @ws_guid "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
  @handshake_max_frame 65_536
  @max_server_frame Bounds.get("server_frame_bytes")
  @max_headers 64
  @max_header_bytes 8_192
  @chunk_bytes 65_536
  @max_recv_bytes 16_777_216
  @max_ack_drain 4_194_304
  # Margin above server deadline for slot wait, encoding, and Hub calls.
  @margin_ms 15_000
  @bad_upgrade "the reply to the upgrade is not a WebSocket upgrade"
  @upgrade_headers ~w(upgrade connection sec-websocket-accept sec-websocket-extensions sec-websocket-protocol)

  @wire_errors ~w(timeout busy closed failed too_large forbidden
                  too_many_projects unknown_project too_many_schedules
                  unknown_schedule)a
  @codes Map.new(Bounds.error_codes(), &{Atom.to_string(&1), &1})
  @text_errors ~w(invalid_model_ref unknown_provider start_failed)a

  @derive {Inspect, except: [:token]}
  defstruct [
    :socket,
    :ip,
    :port,
    :token,
    buf: "",
    peer_closed?: false,
    max_frame: @handshake_max_frame,
    next_id: 1,
    queued: :queue.new()
  ]

  @type t :: %__MODULE__{}
  @type connect_error :: {:refused, non_neg_integer()} | :broken | String.t()
  @type op_error :: atom() | {atom(), String.t()} | {:extension, String.t(), String.t()}

  @doc "Whether `reason` is a wire-level error code."
  defguard wire_error?(reason) when reason in @wire_errors

  @doc "Human-readable text for a wire-level error code."
  @spec error_text(atom()) :: String.t()
  def error_text(:timeout), do: "no answer from the server"
  def error_text(:busy), do: "too many requests wait"
  def error_text(:closed), do: "no connection to the server"
  def error_text(:failed), do: "the server failed"
  def error_text(:too_large), do: "over the request bound"
  def error_text(:forbidden), do: "not allowed"
  def error_text(:too_many_projects), do: "too many projects"
  def error_text(:unknown_project), do: "no such project"
  def error_text(:too_many_schedules), do: "too many schedules"
  def error_text(:unknown_schedule), do: "no such schedule"

  @doc "Human-readable text for a wire connection termination reason."
  @spec down_text(term()) :: String.t()
  def down_text({:shutdown, :broken}), do: "the server broke the wire contract"
  def down_text({:shutdown, {:closed, 4408}}), do: "the server closed a slow connection"
  def down_text({:shutdown, {:closed, _code}}), do: "the server closed the connection"

  def down_text(reason) when wire_error?(reason),
    do: "could not subscribe to the session: " <> error_text(reason)

  def down_text(_reason), do: "the connection to the server ended"

  @doc """
  Connects to the server at `ip` and `port`, upgrades to WebSocket, and passes
  the challenge/hello/welcome handshake with the token returned by `token`, all
  within `timeout` milliseconds. Closes the socket on every error; no error holds
  the token.
  """
  @spec connect(:inet.ip_address(), :inet.port_number(), (-> binary()), pos_integer()) ::
          {:ok, t()} | {:error, connect_error()}
  def connect(ip, port, token, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    tcp_opts = [
      :binary,
      active: false,
      packet: :http_bin,
      packet_size: @max_header_bytes,
      buffer: 65_536,
      send_timeout: timeout,
      send_timeout_close: true
    ]

    case :gen_tcp.connect(ip, port, tcp_opts, left(deadline)) do
      {:ok, socket} -> connected(socket, ip, port, token, timeout, deadline)
      {:error, reason} -> {:error, tcp_error_text(reason, timeout)}
    end
  end

  @doc "Opens a fresh connection to the same server endpoint and token as `client`."
  @spec reconnect(t(), pos_integer()) :: {:ok, t()} | {:error, connect_error()}
  def reconnect(%__MODULE__{ip: ip, port: port, token: token}, timeout),
    do: connect(ip, port, token, timeout)

  @doc "Closes the client's TCP socket."
  @spec close(t()) :: :ok
  def close(%__MODULE__{socket: socket}), do: :gen_tcp.close(socket)

  @doc """
  Sends a wire request `op` with `params` and blocks until its matching `res`
  frame arrives. Any `event` or `session_end` frames received before `res` are
  queued on the returned client so `next_event/2` delivers them in order.
  """
  @spec request(t(), String.t(), map(), keyword()) ::
          {:ok, map(), t()} | {:error, op_error(), t()}
  def request(%__MODULE__{} = client, op, params, opts \\ []) do
    id = Integer.to_string(client.next_id)
    frame = %{"type" => "req", "id" => id, "op" => op, "params" => params}
    payload = IO.iodata_to_binary(Frame.encode(frame))

    if byte_size(payload) > Frame.max_request() do
      {:error, :too_large, client}
    else
      client = %{client | next_id: client.next_id + 1}
      deadline = request_deadline(op, opts[:timeout])

      case send_frame(client.socket, 1, payload) do
        :ok -> await_reply(client, op, id, deadline)
        {:error, _reason} -> {:error, :closed, client}
      end
    end
  end

  @doc """
  Reads the next subscription event or `session_end` for `sub`, draining queued
  frames first, answering server pings, and sending `ack` every 1,024th `seq`.
  """
  @spec next_event(t(), String.t()) ::
          {:event, map(), t()}
          | {:session_end, :stopped | :crashed}
          | {:closed, non_neg_integer() | nil}
          | :broken
  def next_event(%__MODULE__{} = client, sub) do
    case :queue.out(client.queued) do
      {{:value, frame}, queued} ->
        dispatch_sub_frame(%{client | queued: queued}, sub, frame)

      {:empty, _} ->
        case recv_json(client, :infinity) do
          {:ok, frame, client} -> dispatch_sub_frame(client, sub, frame)
          {:close, code, _client} -> {:closed, code}
          {:error, :broken, _client} -> :broken
          {:error, _closed, _client} -> {:closed, nil}
        end
    end
  end

  defp dispatch_sub_frame(client, sub, %{
         "type" => "event",
         "sub" => sub,
         "event" => %{"seq" => seq} = event
       })
       when is_integer(seq) and seq >= 0 do
    case maybe_ack(client, sub, seq) do
      {:ok, client} -> {:event, event, client}
      {:error, _reason} -> {:closed, nil}
    end
  end

  defp dispatch_sub_frame(_client, sub, %{
         "type" => "session_end",
         "sub" => sub,
         "reason" => reason
       })
       when reason in ["stopped", "crashed"],
       do: {:session_end, String.to_existing_atom(reason)}

  defp dispatch_sub_frame(_client, _sub, _other), do: :broken

  # Ack every 1,024th event immediately unless the peer already sent FIN.
  # Before writing an ack, drain ready kernel bytes (bounded at @max_ack_drain) so a slow
  # client detects an already-closed peer and preserves any buffered 4408 close frame
  # instead of triggering TCP RST by writing to a closed socket.
  defp maybe_ack(%__MODULE__{peer_closed?: false} = client, sub, seq)
       when rem(seq, 1_024) == 0 do
    case drain_ready(client) do
      %__MODULE__{peer_closed?: true} = client ->
        {:ok, client}

      client ->
        payload =
          IO.iodata_to_binary(Frame.encode(%{"type" => "ack", "sub" => sub, "seq" => seq}))

        case send_frame(client.socket, 1, payload) do
          :ok ->
            {:ok, client}

          {:error, reason} when reason in [:closed, :epipe] ->
            {:ok, %{client | peer_closed?: true}}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp maybe_ack(client, _sub, _seq), do: {:ok, client}

  defp drain_ready(%__MODULE__{socket: socket, buf: buf} = client) do
    {chunks, closed?} = drain_chunks(socket, [], byte_size(buf))

    buf =
      case chunks do
        [] -> buf
        _ -> IO.iodata_to_binary([buf | Enum.reverse(chunks)])
      end

    %{client | buf: buf, peer_closed?: closed?}
  end

  defp drain_chunks(_socket, acc, bytes) when bytes >= @max_ack_drain, do: {acc, false}

  defp drain_chunks(socket, acc, bytes) do
    case :gen_tcp.recv(socket, 0, 0) do
      {:ok, data} -> drain_chunks(socket, [data | acc], bytes + byte_size(data))
      {:error, :closed} -> {acc, true}
      {:error, _timeout_or_other} -> {acc, false}
    end
  end

  defp await_reply(client, op, id, deadline) do
    case recv_json(client, deadline) do
      {:ok, %{"type" => "res", "id" => ^id} = res, client} ->
        decode_reply(op, res, client)

      {:ok, %{"type" => type} = frame, client} when type in ["event", "session_end"] ->
        await_reply(%{client | queued: :queue.in(frame, client.queued)}, op, id, deadline)

      {:ok, _other, client} ->
        {:error, :broken, client}

      {:close, _code, client} ->
        {:error, :closed, client}

      {:error, :timeout, client} ->
        {:error, :timeout, client}

      {:error, :broken, client} ->
        {:error, :broken, client}

      {:error, _closed, client} ->
        {:error, :closed, client}
    end
  end

  defp decode_reply(_op, %{"ok" => true, "result" => %{} = result}, client),
    do: {:ok, result, client}

  defp decode_reply(op, %{"ok" => false, "error" => %{"code" => code, "text" => text}}, client)
       when is_binary(code) and is_binary(text) do
    case Map.fetch(@codes, code) do
      {:ok, atom} when atom in @text_errors ->
        {:error, {atom, text}, client}

      {:ok, atom} ->
        {:error, atom, client}

      :error ->
        if not Ops.reserved?(op) and valid_extension_code?(code) do
          {:error, {:extension, code, text}, client}
        else
          {:error, :broken, client}
        end
    end
  end

  defp decode_reply(_op, _other, client), do: {:error, :broken, client}

  defp valid_extension_code?(code) do
    byte_size(code) in 1..64 and
      Enum.all?(:binary.bin_to_list(code), &(&1 in 33..126 and &1 != ?:))
  end

  defp request_deadline(_op, timeout) when is_integer(timeout),
    do: System.monotonic_time(:millisecond) + timeout

  defp request_deadline(op, nil) do
    case Ops.deadline(op) do
      :infinity -> :infinity
      ms -> System.monotonic_time(:millisecond) + ms + @margin_ms
    end
  end

  # --- Handshake ---

  defp connected(socket, ip, port, token, timeout, deadline) do
    client = %__MODULE__{
      socket: socket,
      ip: ip,
      port: port,
      token: token,
      max_frame: @handshake_max_frame
    }

    with :ok <- upgrade(socket, ip, port, timeout, deadline),
         :ok <- set_raw(socket, timeout),
         {:ok, nonce, client} <- read_challenge(client, deadline, timeout),
         :ok <- check_deadline(deadline, timeout),
         :ok <- send_hello(socket, nonce, token, timeout),
         {:ok, client} <- read_welcome(client, deadline, timeout),
         :ok <- check_deadline(deadline, timeout) do
      {:ok, %{client | max_frame: @max_server_frame}}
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

    with :ok <- send_raw(socket, request, timeout),
         :ok <- read_status(socket, deadline, timeout),
         {:ok, headers} <- read_headers(socket, %{}, 0, deadline, timeout),
         :ok <- check_upgrade_headers(headers, key),
         do: check_deadline(deadline, timeout)
  end

  defp read_status(socket, deadline, timeout) do
    case recv_http(socket, deadline, timeout) do
      {:ok, {:http_response, {1, 1}, 101, _reason}} ->
        :ok

      {:ok, {:http_response, {1, 0}, 101, _reason}} ->
        {:error, @bad_upgrade}

      {:ok, {:http_response, {1, v}, code, _}} when v in [0, 1] and code in 100..599 ->
        {:error, "the upgrade got HTTP #{code}"}

      {:ok, _other} ->
        {:error, @bad_upgrade}

      {:error, _} = error ->
        error
    end
  end

  defp read_headers(_socket, _headers, count, _deadline, _timeout) when count > @max_headers,
    do: {:error, @bad_upgrade}

  defp read_headers(socket, headers, count, deadline, timeout) do
    case recv_http(socket, deadline, timeout) do
      {:ok, :http_eoh} ->
        {:ok, headers}

      {:ok, {:http_header, _len, field, _raw, value}} ->
        key = header_key(field)

        headers =
          if key in @upgrade_headers,
            do: Map.update(headers, key, [trim_ows(value)], &[trim_ows(value) | &1]),
            else: headers

        read_headers(socket, headers, count + 1, deadline, timeout)

      {:ok, _other} ->
        {:error, @bad_upgrade}

      {:error, _} = error ->
        error
    end
  end

  defp recv_http(socket, deadline, timeout) do
    case left(deadline) do
      0 ->
        {:error, "no welcome from the server in #{timeout} ms"}

      wait ->
        case :gen_tcp.recv(socket, 0, wait) do
          {:ok, packet} -> {:ok, packet}
          {:error, :emsgsize} -> {:error, @bad_upgrade}
          {:error, reason} -> {:error, tcp_error_text(reason, timeout)}
        end
    end
  end

  defp set_raw(socket, timeout) do
    case :inet.setopts(socket, packet: :raw, packet_size: 0) do
      :ok -> :ok
      {:error, reason} -> {:error, tcp_error_text(reason, timeout)}
    end
  end

  defp header_key(atom) when is_atom(atom),
    do: atom |> Atom.to_string() |> String.downcase(:ascii)

  defp header_key(bin) when is_binary(bin), do: String.downcase(bin, :ascii)

  defp trim_ows(bin), do: String.trim(bin, " ") |> String.trim("\t") |> String.trim(" ")

  defp check_upgrade_headers(headers, key) do
    expected = Base.encode64(:crypto.hash(:sha, key <> @ws_guid))

    upgrade_ok? =
      case Map.get(headers, "upgrade") do
        [val] -> String.downcase(val, :ascii) == "websocket"
        _ -> false
      end

    connection_ok? =
      headers
      |> Map.get("connection", [])
      |> Enum.any?(fn value ->
        value
        |> String.split(",")
        |> Enum.any?(&(String.downcase(trim_ows(&1), :ascii) == "upgrade"))
      end)

    accept_ok? = Map.get(headers, "sec-websocket-accept") == [expected]

    no_unrequested? =
      not Map.has_key?(headers, "sec-websocket-extensions") and
        not Map.has_key?(headers, "sec-websocket-protocol")

    if upgrade_ok? and connection_ok? and accept_ok? and no_unrequested?,
      do: :ok,
      else: {:error, @bad_upgrade}
  end

  defp read_challenge(client, deadline, timeout) do
    case recv_handshake(client, deadline, timeout) do
      {:ok, %{"type" => "challenge", "nonce" => nonce}, client} when is_binary(nonce) ->
        case Base.decode64(nonce) do
          {:ok, <<_::binary-size(32)>> = bytes} -> {:ok, bytes, client}
          _ -> {:error, :broken}
        end

      {:ok, _other, _client} ->
        {:error, :broken}

      {:error, _} = error ->
        error
    end
  end

  defp send_hello(socket, nonce, token, timeout) do
    proof = :crypto.mac(:hmac, :sha256, :crypto.hash(:sha256, token.()), nonce)

    frame = %{
      "type" => "hello",
      "protocol" => WebSocket.protocol(),
      "proof" => Base.encode64(proof)
    }

    payload = IO.iodata_to_binary(Frame.encode(frame))

    case send_frame(socket, 1, payload) do
      :ok -> :ok
      {:error, reason} -> {:error, tcp_error_text(reason, timeout)}
    end
  end

  defp read_welcome(client, deadline, timeout) do
    protocol = WebSocket.protocol()

    case recv_handshake(client, deadline, timeout) do
      {:ok, %{"type" => "welcome", "protocol" => ^protocol} = frame, client} ->
        if valid_extensions?(Map.get(frame, "extensions")),
          do: {:ok, client},
          else: {:error, :broken}

      {:ok, %{"type" => "refused", "code" => "protocol", "server_protocol" => server}, _client}
      when is_integer(server) and server >= 0 and server != protocol ->
        {:error, {:refused, server}}

      {:ok, _other, _client} ->
        {:error, :broken}

      {:error, _} = error ->
        error
    end
  end

  defp valid_extensions?(nil), do: true

  defp valid_extensions?(list) when is_list(list) and length(list) <= 64,
    do: Enum.all?(list, &(is_binary(&1) and Regex.match?(~r/\A[a-z0-9_]{1,64}\z/, &1)))

  defp valid_extensions?(_other), do: false

  defp recv_handshake(client, deadline, timeout) do
    case recv_json(client, deadline) do
      {:ok, frame, client} -> {:ok, frame, client}
      {:close, code, _client} -> {:error, close_text(code)}
      {:error, :broken, _client} -> {:error, :broken}
      {:error, reason, _client} -> {:error, tcp_error_text(reason, timeout)}
    end
  end

  # --- RFC 6455 Framing ---

  defp recv_json(client, deadline) do
    case recv_text(client, deadline, nil) do
      {:ok, text, client} ->
        case JSON.decode(text) do
          {:ok, %{"type" => type} = frame} when is_binary(type) -> {:ok, frame, client}
          _ -> {:error, :broken, client}
        end

      other ->
        other
    end
  end

  defp recv_text(client, deadline, frag) do
    case read_frame(client, deadline, frag) do
      {:ok, fin, op, payload, client} -> handle_frame(client, deadline, fin, op, payload, frag)
      {:error, reason, client} -> {:error, reason, client}
    end
  end

  defp handle_frame(%__MODULE__{peer_closed?: true} = client, deadline, 1, 9, _payload, frag),
    do: recv_text(client, deadline, frag)

  defp handle_frame(client, deadline, 1, 9, payload, frag) do
    case send_frame(client.socket, 10, payload) do
      :ok -> recv_text(client, deadline, frag)
      {:error, reason} -> {:error, reason, client}
    end
  end

  defp handle_frame(client, deadline, 1, 10, _payload, frag),
    do: recv_text(client, deadline, frag)

  defp handle_frame(client, _deadline, 1, 8, "", _frag), do: {:close, 1000, client}

  defp handle_frame(client, _deadline, 1, 8, <<code::16, reason::binary>>, _frag) do
    if valid_close_code?(code) and String.valid?(reason),
      do: {:close, code, client},
      else: {:error, :broken, client}
  end

  defp handle_frame(client, _deadline, 1, 8, _one_byte, _frag), do: {:error, :broken, client}

  defp handle_frame(client, _deadline, 1, 1, payload, nil), do: {:ok, payload, client}

  defp handle_frame(client, deadline, 0, 1, payload, nil),
    do: recv_text(client, deadline, {[payload], byte_size(payload)})

  defp handle_frame(client, deadline, 0, 0, payload, {chunks, bytes}),
    do: recv_text(client, deadline, {[payload | chunks], bytes + byte_size(payload)})

  defp handle_frame(client, _deadline, 1, 0, payload, {chunks, _bytes}),
    do: {:ok, IO.iodata_to_binary(Enum.reverse([payload | chunks])), client}

  defp read_frame(client, deadline, frag) do
    with {:ok, <<fin::1, rsv::3, op::4, mask::1, len::7>>, client} <-
           read_exact(client, 2, deadline),
         :ok <- check_bits(rsv, mask),
         {:ok, payload_len, client} <- read_length(client, len, deadline),
         :ok <- check_frame(fin, op, payload_len, client.max_frame, frag),
         {:ok, payload, client} <- read_exact(client, payload_len, deadline) do
      {:ok, fin, op, payload, client}
    else
      {:error, reason, client} -> {:error, reason, client}
      {:error, reason} -> {:error, reason, client}
    end
  end

  defp check_bits(0, 0), do: :ok
  defp check_bits(_rsv, _mask), do: {:error, :broken}

  defp read_length(client, len, _deadline) when len < 126, do: {:ok, len, client}

  defp read_length(client, 126, deadline) do
    with {:ok, <<len::16>>, client} <- read_exact(client, 2, deadline) do
      if len >= 126, do: {:ok, len, client}, else: {:error, :broken, client}
    end
  end

  defp read_length(client, 127, deadline) do
    with {:ok, <<msb::1, len::63>>, client} <- read_exact(client, 8, deadline) do
      if msb == 0 and len >= 65_536, do: {:ok, len, client}, else: {:error, :broken, client}
    end
  end

  defp check_frame(1, op, len, _max, _frag) when op in [8, 9, 10] and len <= 125, do: :ok
  defp check_frame(_fin, op, _len, _max, _frag) when op in [8, 9, 10], do: {:error, :broken}
  defp check_frame(_fin, 1, len, max, nil) when len <= max, do: :ok
  defp check_frame(_fin, 0, len, max, {_chunks, bytes}) when bytes + len <= max, do: :ok
  defp check_frame(_fin, _op, _len, _max, _frag), do: {:error, :broken}

  defp read_exact(client, 0, _deadline), do: {:ok, "", client}

  defp read_exact(%__MODULE__{buf: buf} = client, len, _deadline) when byte_size(buf) >= len do
    <<chunk::binary-size(^len), rest::binary>> = buf
    {:ok, chunk, %{client | buf: rest}}
  end

  defp read_exact(%__MODULE__{buf: buf, peer_closed?: true} = client, len, _deadline)
       when byte_size(buf) < len,
       do: {:error, :closed, client}

  defp read_exact(%__MODULE__{buf: buf} = client, len, deadline) do
    need = len - byte_size(buf)

    case recv_at_least(client.socket, need, deadline, []) do
      {:ok, data} ->
        full = if buf == "", do: data, else: buf <> data
        <<chunk::binary-size(^len), rest::binary>> = full
        {:ok, chunk, %{client | buf: rest}}

      {:error, reason} ->
        {:error, reason, client}
    end
  end

  # For small reads (headers and typical frames), call `:gen_tcp.recv(socket, 0, wait)`
  # so one syscall pulls up to `buffer:` (64 KiB) of queued frames into `buf`.
  # For large reads (> 64 KiB), read in <= 16 MiB exact chunks so payloads up to
  # `server_frame_bytes` never hit `inet_drv`'s 64 MiB single-recv cap.
  defp recv_at_least(_socket, need, _deadline, acc) when need <= 0,
    do: {:ok, IO.iodata_to_binary(Enum.reverse(acc))}

  defp recv_at_least(socket, need, deadline, acc) when need <= @chunk_bytes do
    case recv_chunk(socket, 0, deadline) do
      {:ok, data} -> recv_at_least(socket, need - byte_size(data), deadline, [data | acc])
      {:error, reason} -> {:error, reason}
    end
  end

  defp recv_at_least(socket, need, deadline, acc) do
    chunk_len = min(need, @max_recv_bytes)

    case recv_chunk(socket, chunk_len, deadline) do
      {:ok, data} -> recv_at_least(socket, need - chunk_len, deadline, [data | acc])
      {:error, reason} -> {:error, reason}
    end
  end

  defp recv_chunk(socket, len, :infinity), do: :gen_tcp.recv(socket, len, :infinity)

  defp recv_chunk(socket, len, deadline) do
    case left(deadline) do
      0 -> {:error, :timeout}
      wait -> :gen_tcp.recv(socket, len, wait)
    end
  end

  defp send_frame(socket, opcode, payload) do
    mask = :crypto.strong_rand_bytes(4)
    size = byte_size(payload)
    masked = xor_mask(mask, payload, size)
    bytes = IO.iodata_to_binary([<<1::1, 0::3, opcode::4>>, payload_len(size), mask, masked])
    send_chunks(socket, bytes)
  end

  defp send_chunks(socket, <<chunk::binary-size(@chunk_bytes), rest::binary>>) do
    with :ok <- :gen_tcp.send(socket, chunk), do: send_chunks(socket, rest)
  end

  defp send_chunks(socket, rest), do: :gen_tcp.send(socket, rest)

  defp payload_len(size) when size < 126, do: <<1::1, size::7>>
  defp payload_len(size) when size < 65_536, do: <<1::1, 126::7, size::16>>
  defp payload_len(size), do: <<1::1, 127::7, size::64>>

  defp xor_mask(_mask, "", 0), do: ""

  defp xor_mask(mask, data, size) do
    key = binary_part(:binary.copy(mask, div(size + 3, 4)), 0, size)
    :crypto.exor(data, key)
  end

  defp send_raw(socket, data, timeout) do
    case :gen_tcp.send(socket, data) do
      :ok -> :ok
      {:error, reason} -> {:error, tcp_error_text(reason, timeout)}
    end
  end

  defp valid_close_code?(code)
       when code in [1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 1012, 1013, 1014],
       do: true

  defp valid_close_code?(code) when code in 3000..4999, do: true
  defp valid_close_code?(_code), do: false

  defp left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp check_deadline(deadline, timeout) do
    if left(deadline) == 0,
      do: {:error, "no welcome from the server in #{timeout} ms"},
      else: :ok
  end

  defp host(ip) when tuple_size(ip) == 4, do: ip |> :inet.ntoa() |> to_string()
  defp host(ip), do: "[" <> (ip |> :inet.ntoa() |> to_string()) <> "]"

  defp close_text(code), do: "the server closed the connection with #{code}"

  defp tcp_error_text(:timeout, timeout), do: "no welcome from the server in #{timeout} ms"
  defp tcp_error_text(:closed, _timeout), do: "the server closed the connection"
  defp tcp_error_text(reason, _timeout), do: to_string(:inet.format_error(reason))
end
