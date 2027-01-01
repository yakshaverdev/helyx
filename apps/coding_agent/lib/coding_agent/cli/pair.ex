defmodule CodingAgent.CLI.Pair do
  @moduledoc false

  alias CodingAgent.Wire
  alias Helyx.Transport.WebSocket.{Pairing, PublicListener}

  def run(opts, [], dir) do
    with :ok <- switches(opts),
         {:ok, kind, name} <- peer_name(opts),
         {:ok, _apps} <- Application.ensure_all_started(:coding_agent),
         {:ok, client} <- find_server(dir) do
      result = create_link(client, kind, name)
      with {:error, text} <- result, do: {:error, CodingAgent.clean_line(text)}
    end
  end

  def run(_opts, args, _dir),
    do: {:error, "pair takes no directory argument, got: #{inspect(args)}"}

  def public_option(nil), do: {:ok, nil}

  def public_option(value) when is_binary(value) do
    case PublicListener.parse_address(value) do
      {:ok, %{port: port, address: address}} ->
        {:ok, {PublicListener.default_bind_ip(), port, address}}

      {:error, :invalid_address} ->
        {:error, "--public takes host:port, got: #{inspect(value)}"}
    end
  end

  defp switches(opts) do
    case Enum.find(Keyword.keys(opts), &(&1 != :client)) do
      nil -> :ok
      name -> {:error, "--#{name} does not combine with pair"}
    end
  end

  defp peer_name(opts) do
    case opts[:client] do
      nil -> {:error, "pair needs --client name"}
      name -> client_name(name)
    end
  end

  defp client_name(name) do
    if Pairing.name?(name),
      do: {:ok, "client", name},
      else: {:error, "--client takes 1 to 64 bytes of a-z, 0-9, and _, got: #{inspect(name)}"}
  end

  defp find_server(dir) do
    case CodingAgent.Attach.connect(dir) do
      {:ok, client} -> {:ok, client}
      :none -> {:error, "no server runs for #{dir}; start one with helyx serve"}
      {:error, text} -> {:error, text}
    end
  end

  defp create_link(client, kind, name) do
    case Wire.request(client, "pair.create", %{"kind" => kind, "name" => name}) do
      {:ok, %{"link" => link, "expires_ms" => expires_ms}, _client}
      when is_binary(link) and is_integer(expires_ms) and expires_ms >= 0 ->
        IO.puts(link)

        IO.puts(
          "helyx: the link is valid for #{div(expires_ms, 60_000)} minutes, for one pairing"
        )

        :ok

      {:ok, _other, _client} ->
        {:error, pair_error(:broken)}

      {:error, code, _client} ->
        {:error, pair_error(code)}
    end
  after
    Wire.close(client)
  end

  defp pair_error(:no_public_listener),
    do: "the server has no public listener; start it with helyx serve --public <host>:<port>"

  defp pair_error(:too_many_links),
    do: "the server holds too many pending links; pair one of them, or wait for one to end"

  defp pair_error(:bad_params), do: "the server refused the peer name"
  defp pair_error(:closed), do: "the connection to the server closed"
  defp pair_error(:broken), do: "the server broke the wire contract"
  defp pair_error(code), do: "the server answered #{code}"
end
