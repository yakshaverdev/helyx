defmodule Helyx.ProductControl.Plug do
  @moduledoc false
  # Loopback-only HTTP JSON endpoint (`POST /control`) for local CLI (`helyx status`,
  # `helyx reload`, `helyx mcp`) control of `Helyx.ProductControl`.
  #
  # Security invariants:
  # - Rejects non-loopback peer IPs (`403`) even if the listener binds `0.0.0.0`.
  # - Rejects any request carrying a browser `Origin` header (`403`).
  # - Authenticates with HMAC-SHA256 proof (`x-helyx-nonce` + `x-helyx-proof`) using
  #   the transport's `:authority` or `:key` closure (never transmitting the raw token).

  import Plug.Conn

  alias Helyx.ProductControl
  alias Helyx.Transport.WebSocket.Authorize

  @max_body 65_536

  @spec call(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def call(conn, config) do
    cond do
      not loopback_ip?(conn.remote_ip) ->
        send_json(conn, 403, %{"ok" => false, "error" => "loopback only"})

      get_req_header(conn, "origin") != [] ->
        send_json(conn, 403, %{"ok" => false, "error" => "browser origins rejected"})

      conn.method != "POST" ->
        send_json(conn, 405, %{"ok" => false, "error" => "method not allowed"})

      true ->
        with {:ok, auth_ctx} <- authenticate(conn, config),
             {:ok, params, conn} <- read_json_body(conn) do
          execute(conn, config.core, params, auth_ctx)
        else
          {:error, status, msg, conn} -> send_json(conn, status, %{"ok" => false, "error" => msg})
          {:error, status, msg} -> send_json(conn, status, %{"ok" => false, "error" => msg})
        end
    end
  end

  defp execute(conn, core, params, auth_ctx) do
    opts = [authorize: &check_access(auth_ctx, &1, &2)]

    case ProductControl.dispatch(core, params, opts) do
      {:ok, result} ->
        send_json(conn, 200, %{"ok" => true, "result" => result})

      {:error, :bad_params, msg} ->
        send_json(conn, 400, %{"ok" => false, "error" => msg})

      {:error, :forbidden, msg} ->
        send_json(conn, 403, %{"ok" => false, "error" => msg})

      {:error, :unavailable, msg} ->
        send_json(conn, 503, %{"ok" => false, "error" => msg})

      {:error, :failed, msg} ->
        send_json(conn, 422, %{"ok" => false, "error" => msg})
    end
  end

  defp authenticate(_conn, %{authority: nil, key: nil}), do: {:ok, nil}

  defp authenticate(conn, %{authority: nil, key: key}) do
    with {:ok, nonce} <- single_header(conn, "x-helyx-nonce", 16..64),
         {:ok, proof} <- single_header(conn, "x-helyx-proof", 1..128),
         true <- Authorize.proof?(key, nonce, proof) do
      {:ok, nil}
    else
      _ -> {:error, 401, "unauthorized"}
    end
  end

  defp authenticate(conn, %{authority: {mod, arg} = authority}) do
    with {:ok, nonce} <- single_header(conn, "x-helyx-nonce", 16..64),
         {:ok, proof} <- single_header(conn, "x-helyx-proof", 1..128) do
      authenticate_authority(authority, mod, arg, nonce, proof)
    else
      _ -> {:error, 401, "unauthorized"}
    end
  end

  defp authenticate_authority(authority, mod, arg, nonce, proof) do
    case Authorize.hello(authority, nonce, %{"token" => nil, "proof" => proof}) do
      {:ok, auth} -> authorize_operator(mod, arg, auth)
      {:close, 4503} -> {:error, 503, "authority unavailable"}
      {:close, _code} -> {:error, 401, "unauthorized"}
    end
  end

  defp authorize_operator(mod, arg, auth) do
    case check_access({mod, arg, auth}, :operator, %{}) do
      :ok -> {:ok, {mod, arg, auth}}
      {:error, :forbidden, msg} -> {:error, 403, msg}
      {:error, :unavailable, msg} -> {:error, 503, msg}
    end
  end

  defp check_access(nil, _access, _params), do: :ok

  defp check_access({mod, arg, auth}, access, params) do
    case mod.check(arg, auth, access, params) do
      :ok -> :ok
      {:error, _code} -> {:error, :forbidden, "forbidden"}
    end
  catch
    :exit, _reason -> {:error, :unavailable, "authority unavailable"}
  end

  defp single_header(conn, name, size_range) do
    case get_req_header(conn, name) do
      [val] when is_binary(val) ->
        if byte_size(val) in size_range, do: {:ok, val}, else: :error

      _ ->
        :error
    end
  end

  defp read_json_body(conn) do
    case Plug.Conn.read_body(conn,
           length: @max_body,
           read_length: @max_body,
           read_timeout: 10_000
         ) do
      {:ok, body, conn} ->
        case decode_json(body) do
          {:ok, map} when is_map(map) -> {:ok, map, conn}
          _ -> {:error, 400, "invalid JSON object", conn}
        end

      {:more, _partial, conn} ->
        {:error, 413, "payload too large", conn}

      {:error, _reason} ->
        {:error, 400, "could not read body", conn}
    end
  end

  defp decode_json(body) do
    Helyx.JSON.decode(body)
  rescue
    _ -> :error
  end

  defp loopback_ip?({127, _, _, _}), do: true
  defp loopback_ip?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback_ip?({0, 0, 0, 0, 0, 65_535, hi, _lo}), do: Bitwise.bsr(hi, 8) == 127
  defp loopback_ip?(_other), do: false

  defp send_json(conn, status, payload) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(payload))
    |> halt()
  end
end
