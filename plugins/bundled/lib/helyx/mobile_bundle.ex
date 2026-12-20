defmodule Helyx.MobileBundle do
  @moduledoc """
  Signed JS bundles of the mobile app over the wire (ADR 0015 §8, ADR 0018).

  One server owns one directory: an Ed25519 signing key (`signing.key`, mode
  `0600`, made on the first start), the bundles (`bundles/<version>.js`), and
  `state.json` with the metadata, the active version, the last known good
  version, and the last failure of each version.

      {Helyx.MobileBundle, dir: Path.join(data_dir, "mobile_bundles"), name: MyApp.Bundles}

  Options: `:dir` (required), `:name`, `:max_bundles` (default 10),
  `:max_bundle_bytes` (default 16 MiB), `:expo_signing_key` (path to an RSA
  private key PEM, raw PEM string, or auto-loaded `expo_signing.pem` in `:dir`
  for signing Expo `/ota/manifest` responses and rollback directives), and
  `:expo_signing_key_id` (default `"main"`).

  A publish signs `version|runtime_version|platform|sha256` and makes the
  version active. A healthy report (the app ran 30 seconds without a crash)
  makes a version the last known good. A failed report of the active version
  rolls active back to the last known good, when one exists and differs.
  A publish over `:max_bundles` removes the oldest bundles, never the active
  one or the last known good one.

  There is one active version for all platforms: a manifest asked for a
  platform is `:none` when the active bundle is for the other platform.
  `Helyx.MobileBundle.Plug` serves the manifest, the bundles, and the health
  reports over HTTP on `Helyx.Transport.WebSocket`.
  """

  use GenServer

  @max_bundles 10
  @max_bundle_bytes 16 * 1024 * 1024
  @max_notes 4_096
  @platforms ["ios", "android", "all"]
  @version ~r/\A[0-9A-Za-z][0-9A-Za-z._+-]{0,63}\z/
  @runtime ~r/\A[0-9A-Za-z][0-9A-Za-z._+-]{0,127}\z/
  @key_id ~r/\A[0-9A-Za-z._-]{1,64}\z/

  @type platform :: String.t()
  @type entry :: %{
          version: String.t(),
          runtime_version: String.t(),
          notes: String.t(),
          platform: platform(),
          sha256: String.t(),
          signature: String.t(),
          published_at: integer()
        }
  @type health :: :healthy | {:failed, String.t()}

  @doc false
  def child_spec(opts),
    do: %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}

  @doc "Starts the server; see the moduledoc for the options."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "The Ed25519 public key that signs the bundles, in base64url without padding."
  @spec public_key(GenServer.server()) :: String.t()
  def public_key(server), do: GenServer.call(server, :public_key)

  @doc """
  Signs and stores a bundle, and makes it active. Takes `:version`,
  `:runtime_version`, `:notes`, `:bundle_binary`, and `:platform`.
  """
  @spec publish(GenServer.server(), map()) ::
          {:ok, entry()}
          | {:error, :invalid_version | :invalid_runtime_version | :invalid_platform}
          | {:error, :invalid_notes | :invalid_bundle | :too_large | :exists}
  def publish(server, attrs), do: GenServer.call(server, {:publish, attrs}, 30_000)

  @doc """
  The manifest of the active bundle, in the JSON shape of
  `clients/mobile/src/lib/ota.ts` with the signature fields. `platform:`
  filters by the platform of the bundle.
  """
  @spec manifest(GenServer.server(), keyword()) :: {:ok, map()} | :none
  def manifest(server, opts \\ []), do: GenServer.call(server, {:manifest, opts[:platform]})

  @doc "The bytes and the metadata of a bundle."
  @spec bundle_bytes(GenServer.server(), String.t()) ::
          {:ok, binary(), entry()} | {:error, :not_found}
  def bundle_bytes(server, version), do: GenServer.call(server, {:bundle, version}, 30_000)

  @doc """
  Records the health of a bundle on a device. `:healthy` makes it the last
  known good; `{:failed, reason}` of the active version rolls back to the last
  known good, when one exists and differs.
  """
  @spec report_health(GenServer.server(), String.t(), health()) ::
          {:ok, map()} | {:error, :not_found}
  def report_health(server, version, health),
    do: GenServer.call(server, {:health, version, health})

  @doc "Makes the last known good version active again."
  @spec rollback(GenServer.server()) :: {:ok, String.t()} | {:error, :no_known_good}
  def rollback(server), do: GenServer.call(server, :rollback)

  @doc "The active and last known good versions, the stored versions, the key, and the failures."
  @spec status(GenServer.server()) :: map()
  def status(server), do: GenServer.call(server, :status)

  @doc """
  Signs an Expo Updates Protocol v1 manifest or directive body with the
  configured RSA private key and returns the `expo-signature` SFV header value,
  or `:none` when Expo code signing is not configured.
  """
  @spec sign_expo(GenServer.server(), binary()) :: {:ok, String.t()} | :none
  def sign_expo(server, body) when is_binary(body),
    do: GenServer.call(server, {:sign_expo, body})

  @doc """
  Checks a manifest and the bundle bytes against a base64url public key: the
  SHA-256 of the bytes and the Ed25519 signature of the canonical payload.
  """
  @spec verify_signature(map(), binary(), String.t()) :: boolean()
  def verify_signature(manifest, bundle, public_key) do
    fields = Map.new(manifest, fn {k, v} -> {to_string(k), v} end)
    parts = Enum.map(~w(version runtimeVersion platform sha256), &fields[&1])

    with true <- is_binary(bundle) and Enum.all?(parts, &is_binary/1),
         true <- Enum.at(parts, 3) == sha256(bundle),
         {:ok, <<_::binary-size(32)>> = key} <- decode(public_key),
         {:ok, <<_::binary-size(64)>> = sig} <- decode(fields["signature"]) do
      :crypto.verify(:eddsa, :none, Enum.join(parts, "|"), sig, [key, :ed25519])
    else
      _ -> false
    end
  end

  defp decode(text) when is_binary(text), do: Base.url_decode64(text, padding: false)
  defp decode(_other), do: :error

  @doc false
  def valid_version?(version), do: is_binary(version) and Regex.match?(@version, version)

  @doc false
  def platforms, do: @platforms

  # Server

  @impl GenServer
  def init(opts) do
    dir = Keyword.fetch!(opts, :dir)

    with :ok <- mkdir(dir),
         :ok <- mkdir(Path.join(dir, "bundles")),
         {:ok, private} <- signing_key(Path.join(dir, "signing.key")),
         {:ok, expo_key, expo_key_id} <- load_expo_signing_key(dir, opts) do
      {public, _private} = :crypto.generate_key(:eddsa, :ed25519, private)

      state =
        Map.merge(load(dir), %{
          dir: dir,
          private: fn -> private end,
          public: Base.url_encode64(public, padding: false),
          expo_key: if(expo_key, do: fn -> expo_key end, else: nil),
          expo_key_id: expo_key_id,
          max_bundles: Keyword.get(opts, :max_bundles, @max_bundles),
          max_bundle_bytes: Keyword.get(opts, :max_bundle_bytes, @max_bundle_bytes)
        })

      {:ok, state}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl GenServer
  def handle_call(:public_key, _from, state), do: {:reply, state.public, state}

  def handle_call({:publish, attrs}, _from, state) do
    with {:ok, entry, bundle} <- validate(attrs, state),
         :ok <- write_atomic(bundle_path(state, entry.version), bundle) do
      entry = sign(entry, state)
      state = %{state | bundles: state.bundles ++ [entry], active: entry.version}
      state = state |> prune() |> save()
      {:reply, {:ok, entry}, state}
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call({:manifest, platform}, _from, state) do
    reply =
      case find(state, state.active) do
        %{platform: p} = entry when platform in [nil, p] or p == "all" ->
          {:ok, manifest_of(entry, state.public)}

        _ ->
          :none
      end

    {:reply, reply, state}
  end

  def handle_call({:bundle, version}, _from, state) do
    with %{} = entry <- find(state, version),
         {:ok, bytes} <- File.read(bundle_path(state, version)) do
      {:reply, {:ok, bytes, entry}, state}
    else
      _ -> {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:health, version, health}, _from, state) do
    if find(state, version) do
      state = state |> health(version, health) |> save()
      {:reply, {:ok, status_of(state)}, state}
    else
      {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call(:rollback, _from, %{last_known_good: good, active: active} = state)
      when is_binary(good) and good != active do
    {:reply, {:ok, good}, save(%{state | active: good})}
  end

  def handle_call(:rollback, _from, state), do: {:reply, {:error, :no_known_good}, state}

  def handle_call(:status, _from, state), do: {:reply, status_of(state), state}

  def handle_call({:sign_expo, _body}, _from, %{expo_key: nil} = state),
    do: {:reply, :none, state}

  def handle_call({:sign_expo, body}, _from, state) do
    sig = :public_key.sign(body, :sha256, state.expo_key.())
    header = ~s(sig="#{Base.encode64(sig)}", keyid="#{state.expo_key_id}", alg="rsa-v1_5-sha256")
    {:reply, {:ok, header}, state}
  end

  defp health(state, version, :healthy), do: %{state | last_known_good: version}

  defp health(state, version, {:failed, reason}) do
    failures = Map.put(state.failures, version, reason)
    good = state.last_known_good

    active =
      if version == state.active and is_binary(good) and good != version,
        do: good,
        else: state.active

    %{state | failures: failures, active: active}
  end

  defp status_of(state) do
    %{
      active: state.active,
      last_known_good: state.last_known_good,
      versions: Enum.map(state.bundles, & &1.version),
      public_key: state.public,
      failures: state.failures
    }
  end

  defp manifest_of(entry, public) do
    %{
      "version" => entry.version,
      "runtimeVersion" => entry.runtime_version,
      "notes" => entry.notes,
      "platform" => entry.platform,
      "sha256" => entry.sha256,
      "signature" => entry.signature,
      "publicKey" => public,
      "url" => "/mobile/bundles/" <> entry.version,
      "publishedAt" => entry.published_at
    }
  end

  defp validate(attrs, state) do
    version = attrs[:version]
    runtime = attrs[:runtime_version]
    notes = attrs[:notes] || ""
    platform = attrs[:platform]
    bundle = attrs[:bundle_binary]

    with :ok <- check(valid_version?(version), :invalid_version),
         :ok <-
           check(is_binary(runtime) and Regex.match?(@runtime, runtime), :invalid_runtime_version),
         :ok <- check(platform in @platforms, :invalid_platform),
         :ok <- check(is_binary(notes) and byte_size(notes) <= @max_notes, :invalid_notes),
         :ok <- check(is_binary(bundle) and bundle != "", :invalid_bundle),
         :ok <- check(byte_size(bundle) <= state.max_bundle_bytes, :too_large),
         :ok <- check(find(state, version) == nil, :exists) do
      {:ok, entry(version, runtime, notes, platform, bundle), bundle}
    end
  end

  defp check(true, _reason), do: :ok
  defp check(false, reason), do: {:error, reason}

  defp entry(version, runtime, notes, platform, bundle) do
    %{
      version: version,
      runtime_version: runtime,
      notes: notes,
      platform: platform,
      sha256: sha256(bundle),
      signature: nil,
      published_at: System.os_time(:second)
    }
  end

  defp sign(entry, state) do
    message = payload(entry.version, entry.runtime_version, entry.platform, entry.sha256)
    signature = :crypto.sign(:eddsa, :none, message, [state.private.(), :ed25519])
    %{entry | signature: Base.url_encode64(signature, padding: false)}
  end

  defp payload(version, runtime, platform, sha),
    do: Enum.join([version, runtime, platform, sha], "|")

  defp sha256(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp find(state, version), do: Enum.find(state.bundles, &(&1.version == version))

  # Oldest first; the active and last known good bundles stay.
  defp prune(%{bundles: bundles, max_bundles: max} = state) when length(bundles) <= max, do: state

  defp prune(state) do
    keep = [state.active, state.last_known_good]

    case Enum.find(state.bundles, &(&1.version not in keep)) do
      nil ->
        state

      old ->
        File.rm(bundle_path(state, old.version))

        prune(%{
          state
          | bundles: List.delete(state.bundles, old),
            failures: Map.delete(state.failures, old.version)
        })
    end
  end

  defp bundle_path(state, version), do: Path.join([state.dir, "bundles", version <> ".js"])

  # Disk

  defp mkdir(dir) do
    with :ok <- File.mkdir_p(dir), do: File.chmod(dir, 0o700)
  end

  defp signing_key(path) do
    case restrict_regular_file(path) do
      :ok ->
        read_signing_key(path)

      {:error, :enoent} ->
        {_public, private} = :crypto.generate_key(:eddsa, :ed25519)
        with :ok <- write_key(path, Base.encode64(private)), do: {:ok, private}

      {:error, reason} ->
        {:error, {:signing_key, reason}}
    end
  end

  defp read_signing_key(path) do
    case File.read(path) do
      {:ok, text} ->
        case Base.decode64(String.trim(text)) do
          {:ok, <<_::binary-size(32)>> = key} -> {:ok, key}
          _ -> {:error, {:bad_signing_key, path}}
        end

      {:error, reason} ->
        {:error, {:signing_key, reason}}
    end
  end

  defp load_expo_signing_key(dir, opts) do
    key_id = Keyword.get(opts, :expo_signing_key_id, "main")

    with true <- is_binary(key_id) and Regex.match?(@key_id, key_id),
         {:ok, key} <- read_expo_key(dir, Keyword.get(opts, :expo_signing_key)) do
      {:ok, key, key_id}
    else
      false -> {:error, :invalid_expo_signing_key_id}
      {:error, _} = error -> error
    end
  end

  defp read_expo_key(dir, nil) do
    path = Path.join(dir, "expo_signing.pem")

    case restrict_regular_file(path) do
      :ok -> read_expo_key_file(path)
      {:error, :enoent} -> {:ok, nil}
      {:error, reason} -> {:error, {:expo_signing_key, reason}}
    end
  end

  defp read_expo_key(_dir, "-----BEGIN " <> _ = pem), do: decode_rsa_key(pem)
  defp read_expo_key(_dir, path) when is_binary(path), do: read_expo_key_file(path)
  defp read_expo_key(_dir, _other), do: {:error, :invalid_expo_signing_key}

  defp restrict_regular_file(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} ->
        if Bitwise.band(mode, 0o077) == 0, do: :ok, else: File.chmod(path, 0o600)

      {:ok, _other} ->
        {:error, :not_regular}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_expo_key_file(path) do
    case File.read(path) do
      {:ok, pem} -> decode_rsa_key(pem)
      {:error, reason} -> {:error, {:expo_signing_key, reason}}
    end
  end

  defp decode_rsa_key(pem) do
    case :public_key.pem_decode(pem) do
      [entry | _] ->
        case :public_key.pem_entry_decode(entry) do
          key when is_tuple(key) and elem(key, 0) == :RSAPrivateKey -> {:ok, key}
          _ -> {:error, :invalid_expo_signing_key}
        end

      _ ->
        {:error, :invalid_expo_signing_key}
    end
  rescue
    _ -> {:error, :invalid_expo_signing_key}
  end

  # Chmod to 0600 before writing the first byte so the key is never readable by others.
  defp write_key(path, data) do
    with {:ok, device} <- File.open(path, [:write, :exclusive, :binary]) do
      try do
        with :ok <- File.chmod(path, 0o600), do: IO.binwrite(device, data)
      after
        File.close(device)
      end
    end
  end

  defp write_atomic(path, data) do
    temp = path <> ".tmp-" <> Integer.to_string(System.unique_integer([:positive]))

    with :ok <- File.write(temp, data, [:binary]),
         :ok <- File.rename(temp, path) do
      :ok
    else
      error ->
        File.rm(temp)
        error
    end
  end

  defp load(dir) do
    with {:ok, text} <- File.read(Path.join(dir, "state.json")),
         {:ok, %{"bundles" => bundles} = data} <- Helyx.JSON.decode(text) do
      %{
        bundles: Enum.map(bundles, &entry_of/1),
        active: data["active"],
        last_known_good: data["last_known_good"],
        failures: data["failures"] || %{}
      }
    else
      _ -> %{bundles: [], active: nil, last_known_good: nil, failures: %{}}
    end
  end

  defp entry_of(map) do
    %{
      version: map["version"],
      runtime_version: map["runtime_version"],
      notes: map["notes"],
      platform: map["platform"],
      sha256: map["sha256"],
      signature: map["signature"],
      published_at: map["published_at"]
    }
  end

  defp save(state) do
    data = %{
      bundles: state.bundles,
      active: state.active,
      last_known_good: state.last_known_good,
      failures: state.failures
    }

    :ok = write_atomic(Path.join(state.dir, "state.json"), JSON.encode!(data))
    state
  end
end
