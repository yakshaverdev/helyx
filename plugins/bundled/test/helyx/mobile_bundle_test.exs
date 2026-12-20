defmodule Helyx.MobileBundleTest do
  # Signed JS bundles of the mobile app (ADR 0015 §8, ADR 0018).
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Helyx.MobileBundle
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir

  defp start(dir, opts \\ [], id \\ make_ref()) do
    start_supervised!({MobileBundle, [dir: dir] ++ opts}, id: id)
  end

  defp publish(server, version, opts \\ []) do
    MobileBundle.publish(server, %{
      version: version,
      runtime_version: Keyword.get(opts, :runtime_version, "0.1.0"),
      notes: Keyword.get(opts, :notes, "notes of #{version}"),
      platform: Keyword.get(opts, :platform, "all"),
      bundle_binary: Keyword.get(opts, :bundle, "console.log(#{inspect(version)});")
    })
  end

  describe "publish and verify" do
    test "a manifest in the client shape, signed by the public key", %{tmp_dir: dir} do
      server = start(dir)
      assert MobileBundle.manifest(server) == :none

      {:ok, _entry} = publish(server, "0.1.2", notes: "Fix swipe gesture")
      {:ok, manifest} = MobileBundle.manifest(server)

      assert %{
               "version" => "0.1.2",
               "runtimeVersion" => "0.1.0",
               "notes" => "Fix swipe gesture",
               "platform" => "all",
               "url" => "/mobile/bundles/0.1.2",
               "publishedAt" => published
             } = manifest

      assert is_integer(published)
      assert manifest["publicKey"] == MobileBundle.public_key(server)
      assert {:ok, bytes, _entry} = MobileBundle.bundle_bytes(server, "0.1.2")
      assert manifest["sha256"] == Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
      assert MobileBundle.verify_signature(manifest, bytes, manifest["publicKey"])
    end

    test "tampered bytes, a tampered manifest, or another key fail", %{tmp_dir: dir} do
      server = start(dir)
      {:ok, _entry} = publish(server, "1.0.0")
      {:ok, manifest} = MobileBundle.manifest(server)
      {:ok, bytes, _entry} = MobileBundle.bundle_bytes(server, "1.0.0")
      key = manifest["publicKey"]

      refute MobileBundle.verify_signature(manifest, bytes <> " ", key)
      refute MobileBundle.verify_signature(%{manifest | "version" => "9.9.9"}, bytes, key)
      refute MobileBundle.verify_signature(%{manifest | "platform" => "ios"}, bytes, key)

      tampered = "alert(1);"
      sha = Base.encode16(:crypto.hash(:sha256, tampered), case: :lower)
      refute MobileBundle.verify_signature(%{manifest | "sha256" => sha}, tampered, key)

      {other, _private} = :crypto.generate_key(:eddsa, :ed25519)

      refute MobileBundle.verify_signature(
               manifest,
               bytes,
               Base.url_encode64(other, padding: false)
             )

      refute MobileBundle.verify_signature(manifest, bytes, "not a key")
      refute MobileBundle.verify_signature(%{}, bytes, key)
    end

    test "invalid input is refused", %{tmp_dir: dir} do
      server = start(dir, max_bundle_bytes: 16)

      for version <- ["", "../etc", "a/b", ".hidden", "1|2", String.duplicate("1", 65), nil] do
        assert publish(server, version) == {:error, :invalid_version}
      end

      assert publish(server, "1.0.0", platform: "web") == {:error, :invalid_platform}

      assert publish(server, "1.0.0", runtime_version: "a|b") ==
               {:error, :invalid_runtime_version}

      assert publish(server, "1.0.0", bundle: "") == {:error, :invalid_bundle}
      assert publish(server, "1.0.0", bundle: String.duplicate("x", 17)) == {:error, :too_large}
      assert {:ok, _entry} = publish(server, "1.0.0", bundle: String.duplicate("x", 16))
      assert publish(server, "1.0.0", bundle: "y") == {:error, :exists}
      assert File.ls!(Path.join(dir, "bundles")) == ["1.0.0.js"]
    end

    test "a platform filter", %{tmp_dir: dir} do
      server = start(dir)
      {:ok, _entry} = publish(server, "1.0.0", platform: "ios")
      assert {:ok, %{"platform" => "ios"}} = MobileBundle.manifest(server, platform: "ios")
      assert MobileBundle.manifest(server, platform: "android") == :none
      assert {:ok, _manifest} = MobileBundle.manifest(server)
    end
  end

  describe "persistence" do
    test "the key, the bundles, and the last known good survive a restart", %{tmp_dir: dir} do
      server = start(dir, [], :first)
      key = MobileBundle.public_key(server)
      {:ok, _entry} = publish(server, "1.0.0")
      {:ok, _status} = MobileBundle.report_health(server, "1.0.0", :healthy)
      {:ok, _entry} = publish(server, "1.1.0")
      stop_supervised!(:first)

      assert File.stat!(Path.join(dir, "signing.key")).mode |> Bitwise.band(0o777) == 0o600

      again = start(dir)
      assert MobileBundle.public_key(again) == key

      assert %{active: "1.1.0", last_known_good: "1.0.0", versions: ["1.0.0", "1.1.0"]} =
               MobileBundle.status(again)

      {:ok, manifest} = MobileBundle.manifest(again)
      {:ok, bytes, _entry} = MobileBundle.bundle_bytes(again, "1.1.0")
      assert MobileBundle.verify_signature(manifest, bytes, key)
    end

    test "tightens existing 0644 signing.key and expo_signing.pem to 0600 on load", %{
      tmp_dir: dir
    } do
      # Seed signing.key via an initial start, then loosen permissions to 0644.
      _server = start(dir, [], :seed)
      stop_supervised!(:seed)
      signing_key_path = Path.join(dir, "signing.key")
      File.chmod!(signing_key_path, 0o644)
      assert Bitwise.band(File.stat!(signing_key_path).mode, 0o777) == 0o644

      # Seed an auto-loaded expo_signing.pem with 0644 permissions.
      rsa = :public_key.generate_key({:rsa, 2048, 65_537})
      pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, rsa)])
      expo_path = Path.join(dir, "expo_signing.pem")
      File.write!(expo_path, pem)
      File.chmod!(expo_path, 0o644)
      assert Bitwise.band(File.stat!(expo_path).mode, 0o777) == 0o644

      reloaded = start(dir, [], :reloaded)
      assert {:ok, _sig} = MobileBundle.sign_expo(reloaded, "payload")
      assert Bitwise.band(File.stat!(signing_key_path).mode, 0o777) == 0o600
      assert Bitwise.band(File.stat!(expo_path).mode, 0o777) == 0o600

      # Explicit expo_signing_key path is owned by the operator and must not be chmod'd,
      # so read-only 0400 (and operator-managed) files load cleanly without mode mutation.
      explicit_dir = Path.join(dir, "explicit")
      explicit_key = Path.join(dir, "custom_expo.pem")
      File.write!(explicit_key, pem)
      File.chmod!(explicit_key, 0o400)
      assert Bitwise.band(File.stat!(explicit_key).mode, 0o777) == 0o400

      explicit_server = start(explicit_dir, [expo_signing_key: explicit_key], :explicit)
      assert {:ok, _sig} = MobileBundle.sign_expo(explicit_server, "payload")
      assert Bitwise.band(File.stat!(explicit_key).mode, 0o777) == 0o400
    end

    test "preserves 0400 owner-only key files without failing or loosening to 0600", %{
      tmp_dir: dir
    } do
      _server = start(dir, [], :seed_ro)
      stop_supervised!(:seed_ro)

      signing_key_path = Path.join(dir, "signing.key")
      File.chmod!(signing_key_path, 0o400)

      rsa = :public_key.generate_key({:rsa, 2048, 65_537})
      pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, rsa)])
      expo_path = Path.join(dir, "expo_signing.pem")
      File.write!(expo_path, pem)
      File.chmod!(expo_path, 0o400)

      on_exit(fn ->
        File.chmod(signing_key_path, 0o600)
        File.chmod(expo_path, 0o600)
      end)

      reloaded = start(dir, [], :reloaded_ro)
      assert {:ok, _sig} = MobileBundle.sign_expo(reloaded, "payload")
      assert Bitwise.band(File.stat!(signing_key_path).mode, 0o777) == 0o400
      assert Bitwise.band(File.stat!(expo_path).mode, 0o777) == 0o400
    end

    test "rejects symlinked signing.key and expo_signing.pem without touching target permissions",
         %{tmp_dir: dir} do
      Process.flag(:trap_exit, true)

      target = Path.join(dir, "target.key")
      File.write!(target, Base.encode64(:crypto.strong_rand_bytes(32)))
      File.chmod!(target, 0o644)

      sym_dir = Path.join(dir, "sym_signing")
      File.mkdir_p!(sym_dir)
      File.ln_s!(target, Path.join(sym_dir, "signing.key"))

      assert {:error, {:signing_key, :not_regular}} = MobileBundle.start_link(dir: sym_dir)
      assert Bitwise.band(File.stat!(target).mode, 0o777) == 0o644

      expo_sym_dir = Path.join(dir, "sym_expo")
      File.mkdir_p!(expo_sym_dir)
      File.ln_s!(target, Path.join(expo_sym_dir, "expo_signing.pem"))

      assert {:error, {:expo_signing_key, :not_regular}} =
               MobileBundle.start_link(dir: expo_sym_dir)

      assert Bitwise.band(File.stat!(target).mode, 0o777) == 0o644
    end
  end

  describe "retention" do
    test "the oldest bundles go, but never the active or last known good", %{tmp_dir: dir} do
      server = start(dir, max_bundles: 3)
      {:ok, _entry} = publish(server, "1.0.0")
      {:ok, _status} = MobileBundle.report_health(server, "1.0.0", :healthy)

      for v <- ~w(1.1.0 1.2.0 1.3.0 1.4.0), do: {:ok, _entry} = publish(server, v)

      assert %{versions: ["1.0.0", "1.3.0", "1.4.0"], active: "1.4.0", last_known_good: "1.0.0"} =
               MobileBundle.status(server)

      assert Enum.sort(File.ls!(Path.join(dir, "bundles"))) ==
               ["1.0.0.js", "1.3.0.js", "1.4.0.js"]

      assert MobileBundle.bundle_bytes(server, "1.1.0") == {:error, :not_found}
    end
  end

  describe "health and rollback" do
    test "healthy promotes, a failed active bundle rolls back", %{tmp_dir: dir} do
      server = start(dir)
      {:ok, _entry} = publish(server, "1.0.0")

      assert {:ok, %{last_known_good: "1.0.0"}} =
               MobileBundle.report_health(server, "1.0.0", :healthy)

      {:ok, _entry} = publish(server, "1.1.0")
      assert %{active: "1.1.0"} = MobileBundle.status(server)

      assert {:ok, %{active: "1.0.0", failures: %{"1.1.0" => "crash at boot"}}} =
               MobileBundle.report_health(server, "1.1.0", {:failed, "crash at boot"})

      assert {:ok, %{"version" => "1.0.0"}} = MobileBundle.manifest(server)
      assert MobileBundle.report_health(server, "2.0.0", :healthy) == {:error, :not_found}
    end

    test "a failure with no last known good keeps the active bundle", %{tmp_dir: dir} do
      server = start(dir)
      {:ok, _entry} = publish(server, "1.0.0")

      assert {:ok, %{active: "1.0.0", last_known_good: nil, failures: %{"1.0.0" => "boom"}}} =
               MobileBundle.report_health(server, "1.0.0", {:failed, "boom"})

      assert MobileBundle.rollback(server) == {:error, :no_known_good}
    end

    test "an explicit rollback", %{tmp_dir: dir} do
      server = start(dir)
      {:ok, _entry} = publish(server, "1.0.0")
      {:ok, _status} = MobileBundle.report_health(server, "1.0.0", :healthy)
      assert MobileBundle.rollback(server) == {:error, :no_known_good}

      {:ok, _entry} = publish(server, "1.1.0")
      assert MobileBundle.rollback(server) == {:ok, "1.0.0"}
      assert %{active: "1.0.0"} = MobileBundle.status(server)
    end
  end

  describe "HTTP" do
    setup %{tmp_dir: dir} do
      core = :"core_#{System.unique_integer([:positive])}"
      start_supervised!({Helyx.Core, name: core, plugins: [Helyx.Provider.Fake]})
      %{core: core, server: start(dir)}
    end

    defp listen(core, opts) do
      transport = start_supervised!({WebSocket, [core: core, port: 0] ++ opts}, id: make_ref())
      "http://127.0.0.1:#{WebSocket.port(transport)}"
    end

    defp get(url), do: Req.get!(url, retry: false, decode_body: false, receive_timeout: 5_000)

    defp health(url, body, token \\ nil, extra_headers \\ []) do
      headers =
        if(token, do: [{"authorization", "Bearer " <> token}], else: []) ++ extra_headers

      Req.post!(url <> "/mobile/health",
        json: body,
        headers: headers,
        retry: false,
        receive_timeout: 5_000
      )
    end

    test "no bundle service answers 404", %{core: core} do
      url = listen(core, [])
      assert get(url <> "/mobile/manifest.json").status == 404
      assert get(url <> "/mobile/bundles/1.0.0").status == 404
    end

    test "manifest and bundle", %{core: core, server: server} do
      url = listen(core, mobile_bundle: server)
      assert get(url <> "/mobile/manifest.json").status == 404

      {:ok, _entry} = publish(server, "1.0.0", platform: "ios")
      response = get(url <> "/mobile/manifest.json")
      assert response.status == 200
      manifest = JSON.decode!(response.body)
      assert manifest["version"] == "1.0.0"

      assert get(url <> "/mobile/manifest.json?platform=ios").status == 200
      assert get(url <> "/mobile/manifest.json?platform=android").status == 404
      assert get(url <> "/mobile/manifest.json?platform=web").status == 400

      headers = [
        {"expo-platform", "ios"},
        {"expo-extra-params", ~s(helyx-hash="#{manifest["sha256"]}")}
      ]

      assert get(url <> "/ota/manifest").status == 204
      expo = Req.get!(url <> "/ota/manifest", headers: headers, retry: false)
      assert expo.status == 200
      assert expo.body["launchAsset"]["url"] == url <> manifest["url"]

      assert Base.url_decode64!(expo.body["launchAsset"]["hash"], padding: false) ==
               Base.decode16!(manifest["sha256"], case: :lower)

      bundle = get(url <> manifest["url"])
      assert bundle.status == 200
      assert ["application/javascript" <> _] = bundle.headers["content-type"]
      assert bundle.headers["x-helyx-sha256"] == [manifest["sha256"]]
      assert bundle.headers["x-helyx-signature"] == [manifest["signature"]]
      assert MobileBundle.verify_signature(manifest, bundle.body, manifest["publicKey"])

      assert get(url <> "/mobile/bundles/9.9.9").status == 404
      assert get(url <> "/mobile/bundles/..%2Fstate.json").status == 404
      assert get(url <> "/mobile/other").status == 404
      assert get(url <> "/mobile/health").status == 405
    end

    test "health reports promote and roll back", %{core: core, server: server} do
      url = listen(core, mobile_bundle: server)
      {:ok, _entry} = publish(server, "1.0.0")

      response = health(url, %{version: "1.0.0", status: "healthy"})
      assert response.status == 200
      assert response.body["last_known_good"] == "1.0.0"

      {:ok, _entry} = publish(server, "1.1.0")
      response = health(url, %{version: "1.1.0", status: "failed", reason: "red screen"})
      assert response.status == 200
      assert response.body["active"] == "1.0.0"
      assert response.body["failures"] == %{"1.1.0" => "red screen"}

      assert health(url, %{version: "2.0.0", status: "healthy"}).status == 404
      assert health(url, %{version: "1.0.0", status: "fine"}).status == 400
      assert health(url, %{version: "1.0.0", status: "failed", reason: 1}).status == 400
      assert health(url, %{version: "1.0.0", reason: String.duplicate("x", 5_000)}).status == 413
    end

    test "a health token guards the reports", %{core: core, server: server} do
      url = listen(core, mobile_bundle: server, mobile_bundle_token: "secret")
      {:ok, _entry} = publish(server, "1.0.0")

      assert health(url, %{version: "1.0.0", status: "healthy"}).status == 401
      assert health(url, %{version: "1.0.0", status: "healthy"}, "wrong").status == 401
      assert health(url, %{version: "1.0.0", status: "healthy"}, "secret").status == 200
      assert get(url <> "/mobile/manifest.json").status == 200
    end

    test "the public listener with no health token refuses reports", %{server: server} do
      {:ok, _entry} = publish(server, "1.0.0")
      body = JSON.encode!(%{version: "1.0.0", status: "healthy"})

      conn =
        Plug.Test.conn(:post, "/mobile/health", body)
        |> MobileBundle.Plug.call(%{server: server, key: nil, listener: :public})

      assert conn.status == 401
      assert %{last_known_good: nil} = MobileBundle.status(server)
    end

    test "loopback health report with an Origin header is refused without a token", %{
      core: core,
      server: server
    } do
      url = listen(core, mobile_bundle: server)
      {:ok, _entry} = publish(server, "1.0.0")

      resp =
        health(url, %{version: "1.0.0", status: "healthy"}, nil, [
          {"origin", "https://evil.example"}
        ])

      assert resp.status == 401
      assert %{last_known_good: nil} = MobileBundle.status(server)

      # Without Origin on loopback, tokenless health report succeeds.
      assert health(url, %{version: "1.0.0", status: "healthy"}).status == 200
      assert %{last_known_good: "1.0.0"} = MobileBundle.status(server)
    end

    test "non-loopback bind IP refuses unauthenticated health reports", %{
      core: core,
      server: server
    } do
      {:ok, _entry} = publish(server, "1.0.0")

      {url_no_token, _log} =
        with_log(fn ->
          listen(core, ip: {0, 0, 0, 0}, token: "ws-secret", mobile_bundle: server)
        end)

      assert health(url_no_token, %{version: "1.0.0", status: "healthy"}).status == 401
      assert %{last_known_good: nil} = MobileBundle.status(server)

      # With a mobile_bundle_token configured, valid Bearer auth is accepted on non-loopback.
      {url_with_token, _log} =
        with_log(fn ->
          listen(core,
            ip: {0, 0, 0, 0},
            token: "ws-secret",
            mobile_bundle: server,
            mobile_bundle_token: "health-secret"
          )
        end)

      assert health(url_with_token, %{version: "1.0.0", status: "healthy"}).status == 401

      assert health(url_with_token, %{version: "1.0.0", status: "healthy"}, "health-secret").status ==
               200

      assert %{last_known_good: "1.0.0"} = MobileBundle.status(server)
    end

    test "signs /ota/manifest and rollback directives when an RSA key is configured", %{
      core: core,
      tmp_dir: dir
    } do
      rsa = :public_key.generate_key({:rsa, 2048, 65_537})
      pub = {:RSAPublicKey, elem(rsa, 2), elem(rsa, 3)}
      pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, rsa)])
      signed_dir = Path.join(dir, "signed_bundles")

      server =
        start_supervised!(
          {MobileBundle, dir: signed_dir, expo_signing_key: pem, expo_signing_key_id: "release"},
          id: :signed_bundles
        )

      url = listen(core, mobile_bundle: server)
      {:ok, _entry} = publish(server, "1.0.0", platform: "ios")
      manifest = get(url <> "/mobile/manifest.json") |> Map.fetch!(:body) |> JSON.decode!()

      expo =
        Req.get!(url <> "/ota/manifest",
          headers: [
            {"expo-platform", "ios"},
            {"expo-extra-params", ~s(helyx-hash="#{manifest["sha256"]}")},
            {"expo-expect-signature", ~s(sig, keyid="release", alg="rsa-v1_5-sha256")}
          ],
          decode_body: false,
          retry: false
        )

      assert expo.status == 200
      [sig_header] = expo.headers["expo-signature"]

      assert [_, sig_b64] =
               Regex.run(
                 ~r/\Asig="([^"]+)", keyid="release", alg="rsa-v1_5-sha256"\z/,
                 sig_header
               )

      assert :public_key.verify(expo.body, :sha256, Base.decode64!(sig_b64), pub)

      assert JSON.decode!(expo.body)["createdAt"] =~
               ~r/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z\z/

      rollback =
        Req.get!(url <> "/ota/manifest",
          headers: [
            {"expo-platform", "ios"},
            {"expo-extra-params", ~s(helyx-rollback="1")},
            {"expo-expect-signature", ~s(sig, keyid="release", alg="rsa-v1_5-sha256")}
          ],
          decode_body: false,
          retry: false
        )

      assert rollback.status == 200

      assert [_, part_sig_b64, directive_body] =
               Regex.run(
                 ~r/expo-signature: sig="([^"]+)", keyid="release", alg="rsa-v1_5-sha256"\r\n\r\n(\{[^\r\n]+\})\r\n--helyx--/,
                 rollback.body
               )

      assert :public_key.verify(directive_body, :sha256, Base.decode64!(part_sig_b64), pub)
      directive = JSON.decode!(directive_body)
      assert directive["type"] == "rollBackToEmbedded"

      assert directive["parameters"]["commitTime"] =~
               ~r/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z\z/
    end

    test "refuses /ota/manifest when client expects a signature and no RSA key is configured", %{
      core: core,
      server: server
    } do
      url = listen(core, mobile_bundle: server)
      {:ok, _entry} = publish(server, "1.0.0", platform: "ios")
      manifest = get(url <> "/mobile/manifest.json") |> Map.fetch!(:body) |> JSON.decode!()

      expect = {"expo-expect-signature", ~s(sig, keyid="main", alg="rsa-v1_5-sha256")}

      resp =
        Req.get!(url <> "/ota/manifest",
          headers: [
            {"expo-platform", "ios"},
            {"expo-extra-params", ~s(helyx-hash="#{manifest["sha256"]}")},
            expect
          ],
          retry: false
        )

      assert resp.status == 503

      rb =
        Req.get!(url <> "/ota/manifest",
          headers: [
            {"expo-platform", "ios"},
            {"expo-extra-params", ~s(helyx-rollback="1")},
            expect
          ],
          retry: false
        )

      assert rb.status == 503
    end

    test "invalid options", %{core: core} do
      assert WebSocket.start_link(core: core, port: 0, mobile_bundle_token: "t") ==
               {:error, :invalid_options}

      assert WebSocket.start_link(core: core, port: 0, mobile_bundle: "x") ==
               {:error, :invalid_options}
    end
  end
end
