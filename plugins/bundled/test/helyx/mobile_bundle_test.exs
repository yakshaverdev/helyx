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

      # Failure with no last known good keeps active and disallows rollback.
      assert {:ok, %{active: "1.0.0", last_known_good: nil, failures: %{"1.0.0" => "boom"}}} =
               health(server, "1.0.0", {:failed, "boom"})

      assert MobileBundle.rollback(server) == {:error, :no_known_good}
      assert {:ok, %{last_known_good: "1.0.0"}} = health(server, "1.0.0", :healthy)
      assert MobileBundle.rollback(server) == {:error, :no_known_good}

      # Explicit rollback succeeds on a clean publish before any failure is recorded on it.
      {:ok, _entry} = publish(server, "1.1.0")
      assert %{active: "1.1.0"} = MobileBundle.status(server)
      assert MobileBundle.rollback(server) == {:ok, "1.0.0"}
      assert %{active: "1.0.0"} = MobileBundle.status(server)

      # Failed active bundle automatically rolls back to last known good.
      {:ok, _entry} = publish(server, "1.2.0")
      assert %{active: "1.2.0"} = MobileBundle.status(server)

      assert {:ok, %{active: "1.0.0", failures: %{"1.2.0" => "crash at boot"}}} =
               health(server, "1.2.0", {:failed, "crash at boot"})

      assert {:ok, %{"version" => "1.0.0"}} = MobileBundle.manifest(server)
      assert health(server, "2.0.0", :healthy) == {:error, :not_found}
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
      assert expo_body["launchAsset"]["url"] == url <> manifest["url"]

      assert Base.url_decode64!(expo_body["launchAsset"]["hash"], padding: false) ==
               Base.decode16!(manifest["sha256"], case: :lower)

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
  end
end
