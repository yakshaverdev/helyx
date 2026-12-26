defmodule Helyx.MobileBundleTest do
  # Signed JS bundles of the mobile app (ADR 0015 §8, ADR 0018).
  use ExUnit.Case, async: true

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

  defp sha256(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)
  defp health(server, version, status), do: MobileBundle.report_health(server, version, status)

  defp set_mode!(path, bits) do
    File.chmod!(path, bits)
    assert mode(path) == bits
    on_exit(fn -> File.chmod(path, 0o600) end)
  end

  defp rsa_keypair do
    rsa = :public_key.generate_key({:rsa, 2048, 65_537})
    pub = {:RSAPublicKey, elem(rsa, 2), elem(rsa, 3)}
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, rsa)])
    {pub, pem}
  end

  describe "publish and verify" do
    test "signs manifests, rejects tampering, and filters by platform", %{tmp_dir: dir} do
      server = start(dir)
      assert MobileBundle.manifest(server) == :none

      {:ok, _entry} = publish(server, "0.1.2", notes: "Fix swipe gesture")
      {:ok, manifest} = MobileBundle.manifest(server)
      {:ok, bytes, _entry} = MobileBundle.bundle_bytes(server, "0.1.2")
      key = manifest["publicKey"]

      assert %{
               "version" => "0.1.2",
               "runtimeVersion" => "0.1.0",
               "notes" => "Fix swipe gesture",
               "platform" => "all",
               "url" => "/mobile/bundles/0.1.2",
               "publishedAt" => published
             } = manifest

      assert is_integer(published)
      assert key == MobileBundle.public_key(server)
      assert manifest["sha256"] == sha256(bytes)
      assert MobileBundle.verify_signature(manifest, bytes, key)

      tampered = "alert(1);"
      {other, _private} = :crypto.generate_key(:eddsa, :ed25519)

      tamper_cases = [
        {"tampered bytes", manifest, bytes <> " ", key},
        {"tampered version", %{manifest | "version" => "9.9.9"}, bytes, key},
        {"tampered platform", %{manifest | "platform" => "ios"}, bytes, key},
        {"rehashed payload", %{manifest | "sha256" => sha256(tampered)}, tampered, key},
        {"wrong key", manifest, bytes, Base.url_encode64(other, padding: false)},
        {"malformed key", manifest, bytes, "not a key"},
        {"empty manifest", %{}, bytes, key}
      ]

      for {label, m, b, k} <- tamper_cases do
        refute MobileBundle.verify_signature(m, b, k), label
      end

      {:ok, _entry} = publish(server, "0.1.3", platform: "ios")
      assert {:ok, %{"platform" => "ios"}} = MobileBundle.manifest(server, platform: "ios")
      assert MobileBundle.manifest(server, platform: "android") == :none
      assert {:ok, _manifest} = MobileBundle.manifest(server)
    end

    test "invalid input is refused", %{tmp_dir: dir} do
      server = start(dir, max_bundle_bytes: 16)

      for version <- [
            "",
            "../etc",
            "a/b",
            ".hidden",
            "1|2",
            "not-semver",
            "01.0.0",
            "1.2",
            String.duplicate("1", 65),
            nil
          ] do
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
  end

  describe "persistence" do
    test "key, bundles, and last known good survive a restart", %{tmp_dir: dir} do
      server = start(dir, [], :first)
      key = MobileBundle.public_key(server)
      {:ok, _entry} = publish(server, "1.0.0")
      {:ok, _status} = health(server, "1.0.0", :healthy)
      {:ok, _entry} = publish(server, "1.1.0")
      stop_supervised!(:first)
      assert mode(Path.join(dir, "signing.key")) == 0o600

      again = start(dir)
      assert MobileBundle.public_key(again) == key
      status = MobileBundle.status(again)
      assert %{active: "1.1.0", last_known_good: "1.0.0", versions: ["1.0.0", "1.1.0"]} = status
      {:ok, manifest} = MobileBundle.manifest(again)
      {:ok, bytes, _entry} = MobileBundle.bundle_bytes(again, "1.1.0")
      assert MobileBundle.verify_signature(manifest, bytes, key)
    end

    test "key files enforce 0600, keep 0400/explicit, and reject symlinks", %{tmp_dir: dir} do
      {_pub, pem} = rsa_keypair()

      for {sub, initial, expected} <- [{"tighten", 0o644, 0o600}, {"preserve", 0o400, 0o400}] do
        sub_dir = Path.join(dir, sub)
        _server = start(sub_dir, [], {:seed, sub})
        stop_supervised!({:seed, sub})
        signing = Path.join(sub_dir, "signing.key")
        expo = Path.join(sub_dir, "expo_signing.pem")
        File.write!(expo, pem)
        set_mode!(signing, initial)
        set_mode!(expo, initial)
        reloaded = start(sub_dir, [], {:reloaded, sub})
        assert {:ok, _sig} = MobileBundle.sign_expo(reloaded, "payload")
        assert {mode(signing), mode(expo)} == {expected, expected}
      end

      # Operator-owned explicit expo_signing_key must load cleanly without mode mutation.
      explicit_key = Path.join(dir, "custom_expo.pem")
      File.write!(explicit_key, pem)
      set_mode!(explicit_key, 0o400)
      explicit = start(Path.join(dir, "explicit"), [expo_signing_key: explicit_key], :explicit)
      assert {:ok, _sig} = MobileBundle.sign_expo(explicit, "payload")
      assert mode(explicit_key) == 0o400

      # Symlinked auto-loaded key files must be rejected without mutating target permissions.
      Process.flag(:trap_exit, true)
      target = Path.join(dir, "target.key")
      File.write!(target, Base.encode64(:crypto.strong_rand_bytes(32)))
      File.chmod!(target, 0o644)
      symlinks = [{"signing.key", :signing_key}, {"expo_signing.pem", :expo_signing_key}]

      for {file, tag} <- symlinks do
        sym_dir = Path.join(dir, "sym_#{tag}")
        File.mkdir_p!(sym_dir)
        File.ln_s!(target, Path.join(sym_dir, file))
        assert MobileBundle.start_link(dir: sym_dir) == {:error, {tag, :not_regular}}
        assert mode(target) == 0o644
      end
    end
  end

  describe "retention, health, and rollback" do
    test "oldest bundles are pruned while keeping active and last known good", %{tmp_dir: dir} do
      server = start(dir, max_bundles: 3)
      {:ok, _entry} = publish(server, "1.0.0")
      {:ok, _status} = health(server, "1.0.0", :healthy)
      for v <- ~w(1.1.0 1.2.0 1.3.0 1.4.0), do: {:ok, _entry} = publish(server, v)

      assert %{versions: ["1.0.0", "1.3.0", "1.4.0"], active: "1.4.0", last_known_good: "1.0.0"} =
               MobileBundle.status(server)

      assert Enum.sort(File.ls!(Path.join(dir, "bundles"))) == ~w(1.0.0.js 1.3.0.js 1.4.0.js)
      assert MobileBundle.bundle_bytes(server, "1.1.0") == {:error, :not_found}
    end

    test "health promotion, auto-rollback on failure, and explicit rollback", %{tmp_dir: dir} do
      server = start(dir)
      {:ok, _entry} = publish(server, "1.0.0")

      # Failure with no last known good keeps active, disallows rollback, and refuses healthy promotion.
      assert {:ok, %{active: "1.0.0", last_known_good: nil, failures: %{"1.0.0" => "boom"}}} =
               health(server, "1.0.0", {:failed, "boom"})

      assert MobileBundle.rollback(server) == {:error, :no_known_good}
      assert {:ok, %{last_known_good: nil}} = health(server, "1.0.0", :healthy)
      assert MobileBundle.rollback(server) == {:error, :no_known_good}

      # Clean active bundle promotes to last_known_good; explicit rollback returns to it.
      {:ok, _entry} = publish(server, "1.0.1")
      assert {:ok, %{last_known_good: "1.0.1"}} = health(server, "1.0.1", :healthy)
      assert MobileBundle.rollback(server) == {:error, :no_known_good}

      {:ok, _entry} = publish(server, "1.1.0")
      assert %{active: "1.1.0"} = MobileBundle.status(server)
      assert MobileBundle.rollback(server) == {:ok, "1.0.1"}
      assert %{active: "1.0.1"} = MobileBundle.status(server)

      # Failed active bundle automatically rolls back to last known good.
      {:ok, _entry} = publish(server, "1.2.0")
      assert %{active: "1.2.0"} = MobileBundle.status(server)

      assert {:ok, %{active: "1.0.1", failures: %{"1.2.0" => "crash at boot"}}} =
               health(server, "1.2.0", {:failed, "crash at boot"})

      assert {:ok, %{"version" => "1.0.1"}} = MobileBundle.manifest(server)
      assert health(server, "2.0.0", :healthy) == {:error, :not_found}

      # Device A reports 1.2.1 healthy, then device B reports 1.2.1 failed:
      # the previous known-good version (1.0.1) is preserved as rollback target.
      {:ok, _entry} = publish(server, "1.2.1")

      assert {:ok, %{active: "1.2.1", last_known_good: "1.2.1"}} =
               health(server, "1.2.1", :healthy)

      assert {:ok, %{active: "1.0.1", last_known_good: "1.0.1"}} =
               health(server, "1.2.1", {:failed, "crash on device B"})

      # Explicit rollback from a healthy active release also falls back to the previous known good.
      {:ok, _entry} = publish(server, "1.2.2")

      assert {:ok, %{active: "1.2.2", last_known_good: "1.2.2"}} =
               health(server, "1.2.2", :healthy)

      assert MobileBundle.rollback(server) == {:ok, "1.0.1"}

      # A failed state.json write must not crash the GenServer or prune existing bundles.
      ro_dir = Path.join(dir, "ro_state")
      ro_server = start(ro_dir, [max_bundles: 2], :ro_state)
      {:ok, _} = publish(ro_server, "1.0.0")
      {:ok, _} = publish(ro_server, "1.0.1")
      File.rm!(Path.join(ro_dir, "state.json"))
      File.mkdir!(Path.join(ro_dir, "state.json"))

      assert {:error, {:write_failed, _reason}} = publish(ro_server, "1.0.2")
      assert Process.alive?(ro_server)
      assert %{active: "1.0.1", versions: ["1.0.0", "1.0.1"]} = MobileBundle.status(ro_server)
      assert Enum.sort(File.ls!(Path.join(ro_dir, "bundles"))) == ~w(1.0.0.js 1.0.1.js)
    end
  end

  describe "HTTP" do
    setup do
      core = :"core_#{System.unique_integer([:positive])}"
      start_supervised!({Helyx.Core, name: core, plugins: [Helyx.Provider.Fake]})
      %{core: core}
    end

    defp listen(core, opts) do
      transport = start_supervised!({WebSocket, [core: core, port: 0] ++ opts}, id: make_ref())
      "http://127.0.0.1:#{WebSocket.port(transport)}"
    end

    defp get(url, headers \\ []) do
      Req.get!(url, headers: headers, retry: false, decode_body: false, receive_timeout: 5_000)
    end

    defp ota(url, extra, headers \\ []) do
      all_headers = [{"expo-platform", "ios"}, {"expo-extra-params", extra} | headers]
      get(url <> "/ota/manifest", all_headers)
    end

    test "config guards, manifest, bundle, and unsigned OTA", %{core: core, tmp_dir: dir} do
      assert WebSocket.start_link(core: core, port: 0, mobile_bundle: "x") ==
               {:error, :invalid_options}

      # Unconfigured transport returns 404 for bundle routes.
      bare_url = listen(core, [])
      assert get(bare_url <> "/mobile/manifest.json").status == 404
      assert get(bare_url <> "/mobile/bundles/1.0.0").status == 404

      server = start(dir)
      url = listen(core, mobile_bundle: server)
      assert get(url <> "/mobile/manifest.json").status == 404

      {:ok, _entry} = publish(server, "1.0.0", platform: "ios")
      manifest_resp = get(url <> "/mobile/manifest.json")
      assert manifest_resp.status == 200
      assert hd(Req.Response.get_header(manifest_resp, "content-type")) =~ "application/json"
      assert %{"version" => "1.0.0"} = manifest = JSON.decode!(manifest_resp.body)

      # Platform filters, bare OTA, path traversal, unknown routes, and disabled HTTP health.
      routes = [
        {"/mobile/manifest.json?platform=ios", 200},
        {"/mobile/manifest.json?platform=android", 404},
        {"/mobile/manifest.json?platform=web", 400},
        {"/ota/manifest", 204},
        {"/mobile/bundles/9.9.9", 404},
        {"/mobile/bundles/..%2Fstate.json", 404},
        {"/mobile/other", 404},
        {"/mobile/health", 404}
      ]

      for {path, status} <- routes do
        assert get(url <> path).status == status, path
      end

      expo = ota(url, ~s(helyx-hash="#{manifest["sha256"]}"))
      assert expo.status == 200
      assert hd(Req.Response.get_header(expo, "content-type")) =~ "application/json"
      expo_body = JSON.decode!(expo.body)
      # Relative URL lets expo-updates resolve against its configured HTTPS URL behind proxies.
      assert expo_body["launchAsset"]["url"] == manifest["url"]

      assert Base.url_decode64!(expo_body["launchAsset"]["hash"], padding: false) ==
               Base.decode16!(manifest["sha256"], case: :lower)

      # Repeated fetches for identical bundle bytes return distinct UUIDs and fresh createdAt >= rollback commitTime.
      rollback_resp = ota(url, ~s(helyx-rollback="1"))
      assert rollback_resp.status == 200
      [_, commit_time] = Regex.run(~r/"commitTime":"([^"]+)"/, rollback_resp.body)
      expo_again = ota(url, ~s(helyx-hash="#{manifest["sha256"]}"))
      assert expo_again.status == 200
      expo_again_body = JSON.decode!(expo_again.body)
      assert expo_again_body["id"] != expo_body["id"]
      assert expo_again_body["createdAt"] >= commit_time

      # Refuse unsigned /ota/manifest and rollback when client expects a signature.
      expect = {"expo-expect-signature", ~s(sig, keyid="main", alg="rsa-v1_5-sha256")}

      for extra <- [~s(helyx-hash="#{manifest["sha256"]}"), ~s(helyx-rollback="1")] do
        assert ota(url, extra, [expect]).status == 503
      end

      bundle = get(url <> manifest["url"])
      assert bundle.status == 200
      assert ["application/javascript" <> _] = bundle.headers["content-type"]
      assert bundle.headers["x-helyx-sha256"] == [manifest["sha256"]]
      assert bundle.headers["x-helyx-signature"] == [manifest["signature"]]
      assert MobileBundle.verify_signature(manifest, bundle.body, manifest["publicKey"])

      opts = [json: %{version: "1.0.0", status: "healthy"}, retry: false, receive_timeout: 5_000]
      assert Req.post!(url <> "/mobile/health", opts).status == 404
      assert %{last_known_good: nil} = MobileBundle.status(server)
    end

    test "signs /ota/manifest and rollback with an RSA key", %{core: core, tmp_dir: dir} do
      {pub, pem} = rsa_keypair()
      opts = [expo_signing_key: pem, expo_signing_key_id: "release"]
      server = start(Path.join(dir, "signed_bundles"), opts, :signed_bundles)
      url = listen(core, mobile_bundle: server)
      {:ok, _entry} = publish(server, "1.0.0", platform: "ios")
      manifest = JSON.decode!(get(url <> "/mobile/manifest.json").body)

      sig_meta = ~s(keyid="release", alg="rsa-v1_5-sha256")
      expect = {"expo-expect-signature", "sig, " <> sig_meta}
      iso_ms = ~r/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z\z/

      expo = ota(url, ~s(helyx-hash="#{manifest["sha256"]}"), [expect])
      assert expo.status == 200
      [sig_header] = expo.headers["expo-signature"]
      assert [_, sig_b64] = Regex.run(~r/\Asig="([^"]+)", #{sig_meta}\z/, sig_header)
      assert :public_key.verify(expo.body, :sha256, Base.decode64!(sig_b64), pub)
      assert JSON.decode!(expo.body)["createdAt"] =~ iso_ms

      rollback = ota(url, ~s(helyx-rollback="1"), [expect])
      assert rollback.status == 200
      part_re = ~r/expo-signature: sig="([^"]+)", #{sig_meta}\r\n\r\n(\{[^\r\n]+\})\r\n--helyx--/
      assert [_, part_sig, body] = Regex.run(part_re, rollback.body)
      assert :public_key.verify(body, :sha256, Base.decode64!(part_sig), pub)
      directive = JSON.decode!(body)
      assert directive["type"] == "rollBackToEmbedded"
      assert directive["parameters"]["commitTime"] =~ iso_ms
    end

    test "publish_export reads expo metadata.json, rejects escapes/symlinks, and serves over mobile_ota extension",
         %{core: core, tmp_dir: dir} do
      server = start(Path.join(dir, "ext_bundles"), [max_bundle_bytes: 1_024], :ext_bundles)
      export_dir = Path.join(dir, "expo_out")
      bundle_rel = "_expo/static/js/ios/index.hbc"
      bundle_file = Path.join(export_dir, bundle_rel)
      File.mkdir_p!(Path.dirname(bundle_file))
      File.write!(bundle_file, "hermes-bundle-v1")

      File.write!(
        Path.join(export_dir, "metadata.json"),
        JSON.encode!(%{"fileMetadata" => %{"ios" => %{"bundle" => bundle_rel}}})
      )

      # Traversal escape in metadata.json is rejected.
      bad_export = Path.join(dir, "bad_export")
      File.mkdir_p!(bad_export)
      outside = Path.join(dir, "secret.txt")
      File.write!(outside, "do-not-publish")

      File.write!(
        Path.join(bad_export, "metadata.json"),
        JSON.encode!(%{"fileMetadata" => %{"ios" => %{"bundle" => "../secret.txt"}}})
      )

      assert {:error, :invalid_bundle} =
               MobileBundle.publish_export(server, %{
                 version: "0.9.0",
                 runtime_version: "0.3.0",
                 platform: "ios",
                 export_dir: bad_export
               })

      # Symlink bundle_path and oversized file are rejected.
      sym = Path.join(dir, "sym.js")
      File.ln_s!(bundle_file, sym)

      assert {:error, :invalid_bundle} =
               MobileBundle.publish_export(server, %{
                 version: "0.9.1",
                 runtime_version: "0.3.0",
                 platform: "ios",
                 bundle_path: sym
               })

      big = Path.join(dir, "big.js")
      File.write!(big, String.duplicate("x", 2_048))

      assert {:error, :too_large} =
               MobileBundle.publish_export(server, %{
                 version: "0.9.2",
                 runtime_version: "0.3.0",
                 platform: "ios",
                 bundle_path: big
               })

      # `platform: "all"` is refused with `export_dir` (Expo exports are platform-specific).
      assert {:error, :invalid_platform} =
               MobileBundle.publish_export(server, %{
                 version: "0.9.3",
                 runtime_version: "0.3.0",
                 platform: "all",
                 export_dir: export_dir
               })

      # Extension ops over WebSocket (`mobile_ota` advertised in welcome.extensions).
      transport = start_supervised!({WebSocket, core: core, port: 0, mobile_bundle: server})
      port = WebSocket.port(transport)
      {:ok, ws} = Helyx.Test.WireClient.upgrade(port)
      nonce = Helyx.Test.WireClient.challenge(ws)
      Helyx.Test.WireClient.send_frame(ws, Helyx.Test.WireClient.hello(nonce, nil))

      {:frame, %{"type" => "welcome", "extensions" => extensions}} =
        Helyx.Test.WireClient.recv(ws)

      assert "mobile_ota" in extensions

      req = fn id, op, params ->
        Helyx.Test.WireClient.send_frame(ws, %{
          "type" => "req",
          "id" => id,
          "op" => op,
          "params" => params
        })

        {:frame, %{"type" => "res", "id" => ^id} = frame} = Helyx.Test.WireClient.recv(ws)
        frame
      end

      # Before publish: mobile.manifest returns not_found.
      assert %{"ok" => false, "error" => %{"code" => "not_found"}} =
               req.("1", "mobile.manifest", %{"platform" => "ios"})

      # Publish from export_dir via mobile.publish.
      assert %{"ok" => true, "result" => published} =
               req.("2", "mobile.publish", %{
                 "version" => "0.3.1",
                 "runtime_version" => "0.3.0",
                 "platform" => "ios",
                 "export_dir" => export_dir,
                 "notes" => "first ota"
               })

      assert published["version"] == "0.3.1"
      assert published["platform"] == "ios"

      assert %{"ok" => true, "result" => manifest} =
               req.("3", "mobile.manifest", %{"platform" => "ios"})

      assert manifest["version"] == "0.3.1"
      assert MobileBundle.verify_signature(manifest, "hermes-bundle-v1", manifest["publicKey"])

      # Healthy report marks last_known_good; a second broken release rolls back to 0.3.1.
      assert %{"ok" => true} =
               req.("4", "mobile.health", %{
                 "version" => "0.3.1",
                 "status" => "healthy"
               })

      assert %{last_known_good: "0.3.1"} = MobileBundle.status(server)

      v2 = Path.join(dir, "v2.hbc")
      File.write!(v2, "hermes-bundle-v2")

      assert %{"ok" => true} =
               req.("5", "mobile.publish", %{
                 "version" => "0.3.2",
                 "runtime_version" => "0.3.0",
                 "platform" => "ios",
                 "bundle_path" => v2
               })

      assert %{"ok" => true} =
               req.("6", "mobile.health", %{
                 "version" => "0.3.2",
                 "status" => "failed",
                 "reason" => "boot crash"
               })

      assert %{active: "0.3.1", last_known_good: "0.3.1"} = MobileBundle.status(server)

      # Stale healthy report from a second device on the failed/rolled-back 0.3.2
      # must NOT promote 0.3.2 back to last_known_good.
      assert %{"ok" => true} =
               req.("7", "mobile.health", %{
                 "version" => "0.3.2",
                 "status" => "healthy"
               })

      assert %{active: "0.3.1", last_known_good: "0.3.1"} = MobileBundle.status(server)
      :gen_tcp.close(ws)
    end
  end
end
