defmodule Helyx.Transport.WebSocket.TLSTest do
  # The public listener and its pin (ADR 0012).
  use ExUnit.Case, async: true

  import Bitwise

  alias Helyx.Hub
  alias Helyx.Provider.Fake
  alias Helyx.Test.{TlsClient, WireClient}
  alias Helyx.Transport.WebSocket
  alias Helyx.Transport.WebSocket.TLS

  @moduletag :tmp_dir
  @public [ip: {127, 0, 0, 1}, port: 0, address: "127.0.0.1:0"]

  defp serve(context) do
    core = :"core_#{System.unique_integer([:positive])}"
    data = Path.join(context.tmp_dir, "data")
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)
    start_supervised!({Helyx.Core, name: core, plugins: [Fake], sessions_dir: data}, id: :core)
    {:ok, tls} = TLS.ensure(context.tmp_dir)
    hub_spec = Supervisor.child_spec({Hub, core: core, default_owner: "owner"}, id: :hub)
    hub = start_supervised!(hub_spec)

    ws =
      start_supervised!(
        {WebSocket, core: core, port: 0, token: "secret", public: @public, tls: tls, pairing: hub}
      )

    Map.merge(context, %{core: core, tls: tls, port: WebSocket.public_port(ws)})
  end

  defp mode(path), do: band(File.stat!(path).mode, 0o777)

  defp assert_tls_error(dir, path, reason) do
    assert {:error, {:tls_file, ^path, ^reason}} = TLS.ensure(dir)
  end

  describe "the certificate" do
    test "persists 0700/0600 files, checks SPKI pin, tightens mode, rotates", %{tmp_dir: dir} do
      {:ok, first} = TLS.ensure(dir)
      key1 = File.read!(first.keyfile)
      cert1 = File.read!(first.certfile)
      assert mode(first.keyfile) == 0o600
      assert mode(Path.dirname(first.keyfile)) == 0o700

      {:ok, second} = TLS.ensure(dir)
      assert first.pin == second.pin
      assert File.read!(second.keyfile) == key1
      assert File.read!(second.certfile) == cert1

      # Pin is unpadded base64url SHA-256 of SubjectPublicKeyInfo (DER and OTP cert forms).
      [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(File.read!(first.certfile))
      assert first.pin == TLS.pin(der)
      assert first.pin == TLS.pin(:public_key.pkix_decode_cert(der, :otp))
      refute first.pin =~ "="

      # Loose key permissions on an existing file are tightened without rotating the key.
      :ok = File.chmod(first.keyfile, 0o644)
      assert {:ok, again} = TLS.ensure(dir)
      assert again.pin == first.pin
      assert mode(first.keyfile) == 0o600

      # Only removing both files triggers key regeneration.
      :ok = File.rm(first.keyfile)
      :ok = File.rm(first.certfile)
      assert {:ok, new} = TLS.ensure(dir)
      assert new.pin != first.pin
      assert File.exists?(new.keyfile)
      assert File.exists?(new.certfile)
    end

    test "rejects missing, mismatched, truncated, or corrupt PEM files", %{tmp_dir: dir} do
      {:ok, tls} = TLS.ensure(dir)
      key = File.read!(tls.keyfile)
      cert = File.read!(tls.certfile)

      :ok = File.rm(tls.certfile)
      assert_tls_error(dir, tls.certfile, :enoent)
      assert File.read!(tls.keyfile) == key
      :ok = File.write(tls.certfile, cert)

      :ok = File.rm(tls.keyfile)
      assert_tls_error(dir, tls.keyfile, :enoent)
      assert File.read!(tls.certfile) == cert
      :ok = File.write(tls.keyfile, key)

      {:ok, other} = TLS.ensure(Path.join(dir, "other"))
      :ok = File.cp(other.certfile, tls.certfile)
      assert_tls_error(dir, tls.certfile, :mismatch)
      :ok = File.write(tls.certfile, cert)

      cut = binary_part(key, 0, 40)
      :ok = File.write(tls.keyfile, cut)
      assert_tls_error(dir, tls.keyfile, :bad_pem)
      assert File.read!(tls.keyfile) == cut

      bad_armor = "-----BEGIN EC PRIVATE KEY-----\nAAAA\n-----END EC PRIVATE KEY-----\n"
      :ok = File.write(tls.keyfile, bad_armor)
      assert_tls_error(dir, tls.keyfile, :bad_pem)
    end
  end

  describe "the public listener" do
    setup context, do: serve(context)

    test "enforces pinning, TLS 1.3, 404 webhooks, and pairing_required", %{
      core: core,
      port: port,
      tls: tls
    } do
      assert {:ok, socket} = TlsClient.upgrade(port, tls.pin)
      :ssl.close(socket)
      assert {:error, _reason} = TlsClient.upgrade(port, String.duplicate("a", 43))

      assert {:error, _reason} = TlsClient.connect(port, tls.pin, versions: [:"tlsv1.2"])
      assert {:ok, tls13} = TlsClient.connect(port, tls.pin, versions: [:"tlsv1.3"])
      :ssl.close(tls13)

      {:ok, hook_s} = TlsClient.connect(port, tls.pin)
      req = "POST /hooks/AAAAAAAAAAAA HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 0\r\n\r\n"
      :ok = :ssl.send(hook_s, req)
      assert {:ok, line} = :ssl.recv(hook_s, 0, 5_000)
      assert line =~ " 404 "
      :ssl.close(hook_s)

      assert {:error, :pairing_required} =
               WebSocket.start_link(core: core, port: 0, public: @public, tls: tls)
    end

    test "refuses server token and unauthenticated hellos with 4401", %{port: port, tls: tls} do
      base = %{"type" => "hello", "protocol" => WebSocket.protocol()}

      hellos = [
        fn nonce -> Map.put(base, "proof", WireClient.proof(nonce, "secret")) end,
        fn _nonce -> Map.merge(base, %{"role" => "client", "client" => "phone"}) end
      ]

      for build_hello <- hellos do
        {:ok, socket} = TlsClient.upgrade(port, tls.pin)
        TlsClient.send_frame(socket, build_hello.(TlsClient.challenge(socket)))
        assert {:close, 4401} = TlsClient.until_close(socket)
        :ssl.close(socket)
      end
    end

    @tag :slow
    test "closes idle TLS and raw TCP connections at handshake_ms", %{port: port, tls: tls} do
      {:ok, raw} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
      {:ok, tls_s} = TlsClient.connect(port, tls.pin)

      try do
        raw_task = Task.async(fn -> :gen_tcp.recv(raw, 0, TLS.handshake_ms() + 5_000) end)
        # Stays open past half of request_ms, then both connections close by handshake_ms.
        assert {:error, :timeout} = :ssl.recv(tls_s, 0, div(TLS.request_ms(), 2))
        assert {:error, :closed} = :ssl.recv(tls_s, 0, TLS.handshake_ms() + 5_000)
        assert {:error, :closed} = Task.await(raw_task, TLS.handshake_ms() + 6_000)
      after
        :ssl.close(tls_s)
        :gen_tcp.close(raw)
      end
    end
  end
end
