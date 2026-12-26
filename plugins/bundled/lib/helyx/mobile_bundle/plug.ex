defmodule Helyx.MobileBundle.Plug do
  @moduledoc """
  The `/mobile` routes of `Helyx.Transport.WebSocket` for a `Helyx.MobileBundle`.

    * `GET /mobile/manifest.json`, with an optional `platform=ios|android`:
      the manifest of the active bundle, or 404 when none is published.
    * `GET /mobile/bundles/<version>`: the bundle as `application/javascript`,
      with the `x-helyx-sha256` and `x-helyx-signature` headers, or 404.

  Both listeners serve the two `GET` routes without a credential: a bundle is
  not a secret, and the client obtains the signed manifest over the
  authenticated TLS-pinned WebSocket, pins the server's Ed25519 signing key on
  first verified manifest, and checks downloaded bundles against the signed
  SHA-256. Bundle health reports go over the authenticated WebSocket
  (`mobile.health`).
  """

  import Plug.Conn

  @doc false
  def call(conn, config) do
    route(conn, conn.path_info, config)
  catch
    :exit, _reason -> conn |> send_resp(503, "") |> halt()
  end

  defp route(%{method: "GET"} = conn, ["ota", "manifest"], config) do
    extras = get_req_header(conn, "expo-extra-params") |> Enum.join(",")

    conn =
      conn
      |> put_resp_header("expo-protocol-version", "1")
      |> put_resp_header("expo-sfv-version", "0")
      |> put_resp_header("cache-control", "no-store")

    if String.contains?(extras, ~s(helyx-rollback="1")) do
      rollback(conn, config)
    else
      with [platform] when platform in ["ios", "android"] <- get_req_header(conn, "expo-platform"),
           {:ok, manifest} <- Helyx.MobileBundle.manifest(config.server, platform: platform),
           true <- String.contains?(extras, ~s(helyx-hash="#{manifest["sha256"]}")) do
        expo(conn, manifest, config)
      else
        _ -> empty(conn, 204)
      end
    end
  end

  defp route(%{method: "GET"} = conn, ["mobile", "manifest.json"], config) do
    with {:ok, platform} <- platform(conn),
         {:ok, manifest} <- Helyx.MobileBundle.manifest(config.server, platform: platform) do
      json(conn, 200, manifest)
    else
      :none -> empty(conn, 404)
      :bad_request -> empty(conn, 400)
    end
  end

  defp route(%{method: "GET"} = conn, ["mobile", "bundles", version], config) do
    with true <- Helyx.MobileBundle.valid_version?(version),
         {:ok, bytes, entry} <- Helyx.MobileBundle.bundle_bytes(config.server, version) do
      conn
      |> put_resp_content_type("application/javascript")
      |> put_resp_header("x-helyx-sha256", entry.sha256)
      |> put_resp_header("x-helyx-signature", entry.signature)
      |> send_resp(200, bytes)
      |> halt()
    else
      _ -> empty(conn, 404)
    end
  end

  defp route(conn, ["mobile", "manifest.json"], _config), do: not_allowed(conn, "GET")
  defp route(conn, ["mobile", "bundles", _version], _config), do: not_allowed(conn, "GET")
  defp route(conn, _path, _config), do: empty(conn, 404)

  defp expo(conn, manifest, config) do
    sha = manifest["sha256"]
    hash = Base.url_encode64(Base.decode16!(sha, case: :lower), padding: false)

    # Use a relative asset path so `expo-updates` resolves it against the
    # configured HTTPS updates URL (surviving TLS-terminating proxies such as
    # `tailscale serve`), and generate a fresh UUID + current `createdAt` on
    # each response so re-installing a rolled-back or re-published bundle is
    # never rejected as older than an earlier rollback directive's `commitTime`.
    asset = manifest["url"]

    body =
      JSON.encode!(%{
        id: uuid_v4(),
        createdAt: iso8601_ms(DateTime.utc_now()),
        runtimeVersion: manifest["runtimeVersion"],
        launchAsset: %{key: sha, hash: hash, contentType: "application/javascript", url: asset},
        assets: [],
        metadata: %{},
        extra: %{helyxVersion: manifest["version"]}
      })

    case expo_signature(conn, config.server, body) do
      {:ok, nil} ->
        conn |> put_resp_content_type("application/json") |> send_resp(200, body) |> halt()

      {:ok, sig} ->
        conn
        |> put_resp_header("expo-signature", sig)
        |> put_resp_content_type("application/json")
        |> send_resp(200, body)
        |> halt()

      :unsigned_refused ->
        empty(conn, 503)
    end
  end

  defp rollback(conn, config) do
    directive =
      JSON.encode!(%{
        type: "rollBackToEmbedded",
        parameters: %{commitTime: iso8601_ms(DateTime.utc_now())}
      })

    case expo_signature(conn, config.server, directive) do
      {:ok, sig} ->
        sig_header = if sig, do: "expo-signature: #{sig}\r\n", else: ""

        body =
          "--helyx\r\nContent-Disposition: form-data; name=\"directive\"\r\nContent-Type: application/json\r\n#{sig_header}\r\n#{directive}\r\n--helyx--\r\n"

        conn
        |> put_resp_header("content-type", "multipart/mixed; boundary=helyx")
        |> send_resp(200, body)
        |> halt()

      :unsigned_refused ->
        empty(conn, 503)
    end
  end

  defp expo_signature(conn, server, body) do
    case Helyx.MobileBundle.sign_expo(server, body) do
      {:ok, sig} ->
        {:ok, sig}

      :none ->
        if get_req_header(conn, "expo-expect-signature") != [],
          do: :unsigned_refused,
          else: {:ok, nil}
    end
  end

  defp iso8601_ms(%DateTime{microsecond: {us, _}} = dt) do
    %{dt | microsecond: {div(us, 1_000) * 1_000, 3}} |> DateTime.to_iso8601()
  end

  defp platform(conn) do
    case fetch_query_params(conn).query_params do
      %{"platform" => p} when p in ["ios", "android"] -> {:ok, p}
      %{"platform" => _other} -> :bad_request
      _none -> {:ok, nil}
    end
  rescue
    Plug.Conn.InvalidQueryError -> :bad_request
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(body))
    |> halt()
  end

  defp not_allowed(conn, method),
    do: conn |> put_resp_header("allow", method) |> empty(405)

  defp empty(conn, status), do: conn |> send_resp(status, "") |> halt()

  defp uuid_v4 do
    <<a::32, b::16, c::12, _::4, d::14, _::2, e::48>> = :crypto.strong_rand_bytes(16)

    <<a::32, b::16, 4::4, c::12, 2::2, d::14, e::48>>
    |> Base.encode16(case: :lower)
    |> then(fn <<p1::binary-size(8), p2::binary-size(4), p3::binary-size(4), p4::binary-size(4),
                 p5::binary-size(12)>> ->
      Enum.join([p1, p2, p3, p4, p5], "-")
    end)
  end
end
