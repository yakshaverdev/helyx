defmodule Helyx.MobileBundle.Extension do
  @moduledoc """
  WebSocket wire extension (`"mobile_ota"`) for signed Expo OTA mobile bundles.

  Exposes three operations without modifying the core wire schema:
  - `mobile.manifest` (`:credential`) — returns the active signed manifest for
    the requested platform.
  - `mobile.health` (`:credential`) — records a device's `:healthy` or
    `{:failed, reason}` report for a published version, triggering automatic
    server-side rollback to last-known-good on failure.
  - `mobile.publish` (`:operator`) — publishes a bundle from a local file
    (`bundle_path`) or `expo export` output directory (`export_dir`).
  """

  @behaviour Helyx.Transport.WebSocket.Extension

  alias Helyx.MobileBundle

  @max_reason_bytes 1_024

  @impl true
  def id, do: "mobile_ota"

  @impl true
  def ops(_server) do
    %{
      "mobile.manifest" => %{
        access: :credential,
        params: %{"platform" => {:optional, :string}}
      },
      "mobile.health" => %{
        access: :credential,
        params: %{
          "version" => {:required, :string},
          "status" => {:required, :string},
          "reason" => {:optional, :string}
        }
      },
      "mobile.publish" => %{
        access: :operator,
        deadline: 30_000,
        params: %{
          "version" => {:required, :string},
          "runtime_version" => {:required, :string},
          "platform" => {:required, :string},
          "bundle_path" => {:optional, :string},
          "export_dir" => {:optional, :string},
          "notes" => {:optional, :string}
        }
      }
    }
  end

  @impl true
  def run("mobile.manifest", values, _env, server) do
    platform = values["platform"]

    if is_nil(platform) or platform in MobileBundle.platforms() do
      safe_call(fn -> fetch_manifest(server, platform) end)
    else
      :bad_params
    end
  end

  def run("mobile.health", %{"version" => version, "status" => status} = values, _env, server)
      when status in ["healthy", "failed"] do
    reason = values["reason"]

    if valid_health_params?(version, reason) do
      report = health_report(status, reason)
      safe_call(fn -> record_health(server, version, report) end)
    else
      :bad_params
    end
  end

  def run("mobile.health", _values, _env, _server), do: :bad_params

  def run("mobile.publish", values, _env, server) do
    attrs = %{
      version: values["version"],
      runtime_version: values["runtime_version"],
      platform: values["platform"],
      bundle_path: values["bundle_path"],
      export_dir: values["export_dir"],
      notes: values["notes"] || ""
    }

    safe_call(fn ->
      case MobileBundle.publish_export(server, attrs) do
        {:ok, entry} ->
          {:ok,
           %{
             "version" => entry.version,
             "runtimeVersion" => entry.runtime_version,
             "platform" => entry.platform,
             "sha256" => entry.sha256,
             "signature" => entry.signature,
             "publicKey" => MobileBundle.public_key(server),
             "expoSigned" => MobileBundle.expo_signed?(server),
             "url" => "/mobile/bundles/" <> entry.version,
             "publishedAt" => entry.published_at
           }}

        {:error, :exists} ->
          {:error, "conflict", "bundle version already exists"}

        {:error, :too_large} ->
          {:error, "too_large", "bundle exceeds maximum size"}

        {:error, reason} when reason in [:not_found, :enoent] ->
          {:error, "not_found", "bundle file not found"}

        {:error, reason}
        when reason in [
               :invalid_version,
               :invalid_runtime_version,
               :invalid_platform,
               :invalid_notes,
               :invalid_bundle
             ] ->
          :bad_params

        {:error, reason} ->
          {:error, "publish_failed", "could not publish bundle: #{inspect(reason)}"}
      end
    end)
  end

  defp fetch_manifest(server, platform) do
    case MobileBundle.manifest(server, platform: platform) do
      {:ok, manifest} -> {:ok, manifest}
      :none -> {:error, "not_found", "no bundle for this platform"}
    end
  end

  defp valid_health_params?(version, reason) do
    MobileBundle.valid_version?(version) and
      (is_nil(reason) or byte_size(reason) <= @max_reason_bytes)
  end

  defp health_report("healthy", _reason), do: :healthy
  defp health_report("failed", reason), do: {:failed, reason || "repeated launch failure"}

  defp record_health(server, version, report) do
    case MobileBundle.report_health(server, version, report) do
      {:ok, _status} ->
        :ok

      {:error, :not_found} ->
        {:error, "not_found", "unknown bundle"}

      {:error, reason} ->
        {:error, "health_failed", "could not record health: #{inspect(reason)}"}
    end
  end

  defp safe_call(fun) do
    fun.()
  catch
    :exit, _reason -> {:error, "unavailable", "mobile bundle server is unavailable"}
  end
end
