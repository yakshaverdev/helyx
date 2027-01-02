defmodule Helyx.MCPServer do
  @moduledoc false
  # The `/mcp` endpoint of the loopback listener:
  # Streamable HTTP with JSON answers only (no SSE), serving `initialize`, `ping`,
  # `tools/list`, and `tools/call` to the harness of one provider process. A grant ties
  # a random bearer token, of which only its SHA-256 is kept, to the provider process
  # that asked for it, and ends with that process. `tools/call` goes to the provider
  # process as `{:mcp_call, caller, ref, name, arguments}`; the provider asks the session
  # to run the tool with a `tool_request` event, so hooks and aborts apply as to any call.

  use GenServer

  import Plug.Conn

  @server "helyx"
  @token_env "HELYX_MCP_TOKEN"
  @protocol "2025-06-18"
  @versions ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"]
  @max_body 1_048_576

  # Bundled coding/loop tools for direct API providers whose capabilities are already
  # provided natively by connected CLI harnesses. Omitting them from `/mcp` avoids
  # duplicate schemas, prompt bloat, and double approval prompts, while still allowing
  # custom product tools (even with the same name) and additive Helyx tools through.
  @harness_duplicates [
    Helyx.Tool.Read,
    Helyx.Tool.Write,
    Helyx.Tool.Edit,
    Helyx.Tool.Bash,
    Helyx.Tool.Grep,
    Helyx.Tool.Find,
    Helyx.Tool.WebFetch,
    Helyx.Tool.Skill,
    Helyx.Tool.Todo,
    Helyx.Tool.ToolSearch
  ]

  def server, do: @server
  def token_env, do: @token_env

  def name(core), do: Module.concat(core, MCP)

  def start_link({core, url}), do: GenServer.start_link(__MODULE__, {core, url}, name: name(core))

  @doc false
  def ensure_table(core) do
    table = name(core)

    try do
      :ets.new(table, [:named_table, :public, read_concurrency: true])
      :created
    rescue
      ArgumentError -> :existing
    end
  end

  @doc false
  def set_url(core, url) when is_binary(url) do
    :ets.insert(name(core), {:url, url})
    :ok
  end

  @doc """
  A grant for the calling provider process: `{:ok, url, token}`, or `:none` when no
  transport of `core` serves `/mcp` or no additive tools remain after filtering
  bundled coding tools that duplicate harness-native tools.
  """
  @spec grant(Helyx.Core.name() | nil, [Helyx.Tool.spec()]) ::
          {:ok, String.t(), String.t()} | :none
  def grant(nil, _tools), do: :none
  def grant(_core, []), do: :none

  def grant(core, tools) do
    case bridged_tools(core, tools) do
      [] -> :none
      filtered -> GenServer.call(name(core), {:grant, self(), filtered})
    end
  rescue
    ArgumentError -> :none
  catch
    :exit, _reason -> :none
  end

  defp bridged_tools(core, tools) do
    skip = duplicate_names(core)
    Enum.reject(tools, &MapSet.member?(skip, &1.name))
  end

  defp duplicate_names(core) do
    core
    |> Helyx.Core.plugins(Helyx.Tool)
    |> Enum.filter(&(&1 in @harness_duplicates))
    |> MapSet.new(& &1.name())
  end

  # Call from the provider process: the underlying grant binds to `self()`.
  @doc false
  @spec http_servers(Helyx.Core.name() | nil, [Helyx.Tool.spec()]) :: [map()]
  def http_servers(core, tools) do
    case grant(core, tools) do
      {:ok, url, token} ->
        header = %{name: "Authorization", value: "Bearer " <> token}
        [%{type: "http", name: @server, url: url, headers: [header]}]

      :none ->
        []
    end
  end

  @impl GenServer
  def init({core, url}) do
    table = name(core)

    if is_binary(url), do: :ets.insert(table, {:url, url})

    grants =
      Enum.reduce(:ets.tab2list(table), %{}, fn
        {hash, pid, _tools}, acc when is_binary(hash) and is_pid(pid) ->
          if Process.alive?(pid) do
            Map.put(acc, Process.monitor(pid), hash)
          else
            :ets.delete(table, hash)
            acc
          end

        _other, acc ->
          acc
      end)

    {:ok, %{table: table, grants: grants}}
  end

  @impl GenServer
  def handle_call({:grant, pid, tools}, _from, state) do
    case :ets.lookup(state.table, :url) do
      [{:url, url}] ->
        token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
        hash = :crypto.hash(:sha256, token)
        :ets.insert(state.table, {hash, pid, tools})
        grants = Map.put(state.grants, Process.monitor(pid), hash)
        {:reply, {:ok, url, token}, %{state | grants: grants}}

      [] ->
        {:reply, :none, state}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {hash, grants} = Map.pop(state.grants, ref)
    if hash, do: :ets.delete(state.table, hash)
    {:noreply, %{state | grants: grants}}
  end

  # The plug of `POST /mcp`, called by `Helyx.Transport.WebSocket` with its Core.
  def call(%Plug.Conn{method: "POST"} = conn, core) do
    with {:ok, pid, tools} <- grant_of(conn, core),
         {:ok, body, conn} <- read_body(conn, length: @max_body, read_timeout: 30_000),
         {:ok, %{} = message} <- Helyx.JSON.decode(body) do
      message(conn, message, pid, tools)
    else
      :unauthorized -> conn |> send_resp(401, "") |> halt()
      {:more, _partial, conn} -> conn |> send_resp(413, "") |> halt()
      {:error, _reason} -> conn |> send_resp(400, "") |> halt()
      {:ok, _other} -> rpc_error(conn, nil, -32_600, "not a JSON-RPC request")
    end
  end

  def call(conn, _core),
    do: conn |> put_resp_header("allow", "POST") |> send_resp(405, "") |> halt()

  defp grant_of(conn, core) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         [{_hash, pid, tools}] <- :ets.lookup(name(core), :crypto.hash(:sha256, token)),
         true <- Process.alive?(pid) do
      {:ok, pid, tools}
    else
      _ -> :unauthorized
    end
  rescue
    # No table: the server of the Core is gone.
    ArgumentError -> :unauthorized
  end

  defp message(conn, %{"id" => id, "method" => method} = request, pid, tools)
       when (is_binary(id) or is_integer(id)) and is_binary(method) do
    case answer(method, Map.get(request, "params", %{}), pid, tools) do
      {:ok, result} -> respond(conn, %{jsonrpc: "2.0", id: id, result: result})
      {:error, code, text} -> rpc_error(conn, id, code, text)
    end
  end

  # Notifications and responses of the client need no answer.
  defp message(conn, _message, _pid, _tools), do: conn |> send_resp(202, "") |> halt()

  defp answer("initialize", params, _pid, _tools) do
    version = if params["protocolVersion"] in @versions, do: params["protocolVersion"]

    {:ok,
     %{
       protocolVersion: version || @protocol,
       capabilities: %{tools: %{}},
       serverInfo: %{name: @server, version: "1"}
     }}
  end

  defp answer("ping", _params, _pid, _tools), do: {:ok, %{}}

  defp answer("tools/list", _params, _pid, tools) do
    list =
      for tool <- tools,
          do: %{name: tool.name, description: tool.description, inputSchema: tool.parameters}

    {:ok, %{tools: list}}
  end

  defp answer("tools/call", %{"name" => name} = params, pid, tools) when is_binary(name) do
    arguments = Map.get(params, "arguments") || %{}
    tool_use_id = extract_tool_use_id(params["_meta"])

    cond do
      not Enum.any?(tools, &(&1.name == name)) -> {:error, -32_602, "unknown tool: " <> name}
      not is_map(arguments) -> {:error, -32_602, "arguments are not an object"}
      true -> {:ok, run(pid, name, arguments, tool_use_id)}
    end
  end

  defp answer(_method, _params, _pid, _tools), do: {:error, -32_601, "method not found"}

  defp extract_tool_use_id(%{} = meta) do
    id = meta["claudecode/toolUseId"] || meta["toolUseId"] || meta["tool_use_id"]

    if is_binary(id) and byte_size(id) in 1..256 and String.valid?(id) and
         not String.contains?(id, <<0>>),
       do: id
  end

  defp extract_tool_use_id(_meta), do: nil

  # The session gives each requested call exactly one result, so only the end of the
  # provider process ends the wait otherwise.
  defp run(pid, name, arguments, tool_use_id) do
    ref = Process.monitor(pid)

    msg =
      if is_binary(tool_use_id),
        do: {:mcp_call, self(), ref, name, arguments, tool_use_id},
        else: {:mcp_call, self(), ref, name, arguments}

    send(pid, msg)

    {status, content} =
      receive do
        {^ref, {status, content}} ->
          Process.demonitor(ref, [:flush])
          {status, content}

        {:DOWN, ^ref, :process, _pid, _reason} ->
          {:error, "the harness session ended"}
      end

    %{content: encode_mcp_content(content), isError: status == :error}
  end

  defp encode_mcp_content(text) when is_binary(text), do: [%{type: "text", text: text}]

  defp encode_mcp_content(blocks) when is_list(blocks) do
    Enum.map(blocks, &encode_mcp_block/1)
  end

  defp encode_mcp_block(%Helyx.Message.Text{text: text}), do: %{type: "text", text: text}

  defp encode_mcp_block(%Helyx.Message.Image{content_type: ct, data: b64}),
    do: %{type: "image", data: b64, mimeType: ct}

  defp encode_mcp_block(block),
    do: %{type: "text", text: Helyx.Message.Content.render_block(block)}

  defp respond(conn, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, JSON.encode!(body))
    |> halt()
  end

  defp rpc_error(conn, id, code, text),
    do: respond(conn, %{jsonrpc: "2.0", id: id, error: %{code: code, message: text}})

  @doc """
  Takes an `{:mcp_call, ...}` message in a provider process: with a running turn the
  action asks the session to run the tool, and `calls` keeps the caller by the call id.
  """
  @spec request(map(), String.t() | nil, tuple()) :: {[Helyx.Provider.action()], map()}
  def request(calls, nil, {:mcp_call, caller, ref, _name, _arguments}),
    do: reject_no_turn(calls, caller, ref)

  def request(calls, nil, {:mcp_call, caller, ref, _name, _arguments, _tool_use_id}),
    do: reject_no_turn(calls, caller, ref)

  def request(calls, turn_id, {:mcp_call, caller, ref, name, arguments}),
    do: dispatch_call(calls, turn_id, caller, ref, name, arguments, nil)

  def request(calls, turn_id, {:mcp_call, caller, ref, name, arguments, tool_use_id}),
    do: dispatch_call(calls, turn_id, caller, ref, name, arguments, tool_use_id)

  defp reject_no_turn(calls, caller, ref) do
    send(caller, {ref, {:error, "no turn of the harness is running"}})
    {[], calls}
  end

  # Keep a distinct "mcp_..." call_id so ToolRuns never collides with harness approval
  # ownership on `tool_use_id`; pass `tool_use_id` as origin_call_id for execution ID join.
  defp dispatch_call(calls, turn_id, caller, ref, name, arguments, tool_use_id) do
    call_id = "mcp_" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    req =
      if is_binary(tool_use_id),
        do: {:tool_request, call_id, name, arguments, tool_use_id},
        else: {:tool_request, call_id, name, arguments, :unjoined}

    {[{:event, turn_id, req}], Map.put(calls, call_id, {caller, ref})}
  end

  @doc "Gives the result of the session for `call_id` to its caller, if it waits."
  @spec result(map(), String.t(), {:ok | :error, String.t() | [Helyx.Message.content_block()]}) ::
          map()
  def result(calls, call_id, result) do
    case Map.pop(calls, call_id) do
      {nil, calls} ->
        calls

      {{caller, ref}, calls} ->
        send(caller, {ref, result})
        calls
    end
  end
end
