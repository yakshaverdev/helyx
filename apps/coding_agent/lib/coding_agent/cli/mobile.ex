defmodule CodingAgent.CLI.Mobile do
  @moduledoc false

  alias CodingAgent.Wire
  alias Helyx.MobileBundle

  @switches [
    version: :string,
    runtime_version: :string,
    platform: :string,
    bundle: :string,
    export_dir: :string,
    notes: :string,
    help: :boolean
  ]

  @help """
  usage: helyx mobile publish --version <ver> --runtime-version <rt> --platform <ios|android|all> (--bundle <file> | --export-dir <dir>) [--notes <text>]
  """

  def run(["publish" | argv], dir) do
    with {:ok, opts} <- parse_publish(argv),
         :ok <- maybe_help(opts),
         {:ok, params} <- build_params(opts),
         {:ok, _apps} <- Application.ensure_all_started(:coding_agent),
         {:ok, client} <- find_server(dir) do
      result = publish(client, params)
      with {:error, text} <- result, do: {:error, CodingAgent.clean_line(text)}
    else
      :help -> :ok
      {:error, _} = err -> err
    end
  end

  def run(["--help"], _dir) do
    IO.write(@help)
    :ok
  end

  def run(["-h"], _dir) do
    IO.write(@help)
    :ok
  end

  def run(_other, _dir),
    do: {:error, "unknown mobile subcommand; use `helyx mobile publish --help`"}

  defp parse_publish(argv) do
    case OptionParser.parse(argv, strict: @switches, aliases: [h: :help]) do
      {opts, [], []} ->
        {:ok, opts}

      {_opts, args, []} ->
        {:error, "mobile publish takes no positional arguments, got: #{inspect(args)}"}

      {_opts, _args, [{opt, _} | _]} ->
        {:error, "unknown option #{opt} for mobile publish"}
    end
  end

  defp maybe_help(opts) do
    if opts[:help] do
      IO.write(@help)
      :help
    else
      :ok
    end
  end

  defp build_params(opts) do
    with {:ok, version} <- check_version(opts[:version]),
         {:ok, runtime} <- check_runtime(opts[:runtime_version]),
         {:ok, platform} <- check_platform(opts[:platform]),
         {:ok, source_key, source_val} <- check_source(opts[:bundle], opts[:export_dir], platform) do
      params = %{
        "version" => version,
        "runtime_version" => runtime,
        "platform" => platform,
        source_key => Path.expand(source_val)
      }

      {:ok, maybe_put_notes(params, opts[:notes])}
    end
  end

  defp check_version(version) do
    if MobileBundle.valid_version?(version),
      do: {:ok, version},
      else: {:error, "mobile publish needs a valid --version"}
  end

  defp check_runtime(runtime) when is_binary(runtime) and runtime != "", do: {:ok, runtime}
  defp check_runtime(_other), do: {:error, "mobile publish needs --runtime-version"}

  defp check_platform(platform) do
    if platform in MobileBundle.platforms(),
      do: {:ok, platform},
      else: {:error, "--platform must be one of ios, android, or all"}
  end

  defp check_source(bundle, export_dir, _platform)
       when is_binary(bundle) and is_binary(export_dir),
       do: {:error, "pass either --bundle or --export-dir, not both"}

  defp check_source(bundle, nil, _platform) when is_binary(bundle),
    do: {:ok, "bundle_path", bundle}

  defp check_source(nil, export_dir, "all") when is_binary(export_dir),
    do:
      {:error,
       "--export-dir requires --platform ios or android (Expo exports are platform-specific)"}

  defp check_source(nil, export_dir, _platform) when is_binary(export_dir),
    do: {:ok, "export_dir", export_dir}

  defp check_source(_bundle, _export_dir, _platform),
    do: {:error, "mobile publish needs --bundle <file> or --export-dir <dir>"}

  defp maybe_put_notes(params, notes) when is_binary(notes), do: Map.put(params, "notes", notes)
  defp maybe_put_notes(params, _other), do: params

  defp find_server(dir) do
    case CodingAgent.Attach.connect(dir) do
      {:ok, client} -> {:ok, client}
      :none -> {:error, "no server runs for #{dir}; start one with helyx serve"}
      {:error, text} -> {:error, text}
    end
  end

  defp publish(client, params) do
    case Wire.request(client, "mobile.publish", params, timeout: 30_000) do
      {:ok, %{"version" => ver, "platform" => plat, "sha256" => sha, "url" => url} = result,
       _client} ->
        IO.puts("helyx: published mobile bundle #{ver} (#{plat}) #{url} sha256=#{sha}")

        if result["expoSigned"] == false do
          IO.puts(
            :stderr,
            "helyx: warning: expo_signing.pem is not configured in mobile_bundles/; code-signed mobile builds will refuse /ota/manifest until you add it"
          )
        end

        if Map.has_key?(params, "export_dir") do
          IO.puts(
            :stderr,
            "helyx: note: OTA publishes JS-only changes; new fonts, images, or native modules require a native build"
          )
        end

        :ok

      {:ok, _other, _client} ->
        {:error, "the server broke the wire contract"}

      {:error, code, _client} ->
        {:error, publish_error(code)}
    end
  after
    Wire.close(client)
  end

  defp publish_error({:extension, "conflict", _text}),
    do: "a mobile bundle with that version already exists"

  defp publish_error({:extension, "too_large", _text}),
    do: "the mobile bundle exceeds the server size limit"

  defp publish_error({:extension, _code, text}), do: text
  defp publish_error(:too_large), do: "the mobile bundle exceeds the server size limit"
  defp publish_error(:not_found), do: "the mobile bundle file was not found"
  defp publish_error(:bad_params), do: "the server refused the mobile publish arguments"
  defp publish_error(:closed), do: "the connection to the server closed"
  defp publish_error(code), do: "the server answered #{code}"
end
