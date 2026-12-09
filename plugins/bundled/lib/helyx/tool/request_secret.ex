defmodule Helyx.Tool.RequestSecret do
  @moduledoc """
  Asks the user for one secret value, such as a token or a password, and
  waits for it (`Helyx.Tool.ask/1`). The request is a `secret` UI block
  (`docs/features/ui-blocks.md`). With `delivery` `"file"`, the default, the
  tool writes the value to a new temporary file of mode 0600 and returns only
  its path, so the value never enters the transcript. With `delivery`
  `"inline"`, the value is the result.
  """

  @behaviour Helyx.Tool

  alias Helyx.Tool.Args

  @no_client "No user can provide a secret in this run."
  @bad_answer "request_secret: the answer of the client did not fit the request"

  @impl true
  def name, do: "request_secret"

  @impl true
  def description do
    "Ask the user for one secret value, such as an API token or a password, and wait for " <>
      "it. With delivery \"file\" (the default) the value goes to a temporary file of mode " <>
      "0600 and you get only its path; read it from there and remove the file after use. " <>
      "Use delivery \"inline\" only when the value must be in your context."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "label" => %{
          "type" => "string",
          "minLength" => 1,
          "maxLength" => 120,
          "description" => "What the secret is, 1 to 120 bytes"
        },
        "hint" => %{
          "type" => "string",
          "maxLength" => 500,
          "description" => "Where the user can find it, 500 bytes at most"
        },
        "delivery" => %{
          "type" => "string",
          "enum" => ["file", "inline"],
          "default" => "file",
          "description" => "\"file\" writes the value to a 0600 file; \"inline\" returns it"
        }
      },
      "required" => ["label"]
    }
  end

  @impl true
  def run(args, _cwd) do
    with {:ok, args} <- Args.check(args, parameters()) do
      opts = [hint: args["hint"], delivery: args["delivery"]]

      case Helyx.Tool.ask(Helyx.UIBlocks.secret(args["label"], opts)) do
        {:ok, answer} -> result(args["delivery"], answer)
        {:error, :no_client} -> {:error, @no_client}
        {:error, :not_running} -> {:error, "request_secret: the call no longer runs"}
      end
    end
  end

  defp result(_delivery, %{"cancelled" => true}),
    do: {:error, "request_secret: cancelled by user"}

  defp result("inline", %{"value" => value}) when is_binary(value), do: {:ok, value}

  defp result("file", %{"value" => value}) when is_binary(value) do
    case write(value) do
      {:ok, path} -> {:ok, "Secret written to #{path} (mode 0600). Remove it after use."}
      {:error, reason} -> {:error, "request_secret: cannot write the file: #{inspect(reason)}"}
    end
  end

  defp result(_delivery, _answer), do: {:error, @bad_answer}

  # The mode is set before the value is written, so the value is never in a
  # file that others can read.
  defp write(value) do
    name = "helyx-secret-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    path = Path.join(System.tmp_dir!(), name)

    with {:ok, file} <- File.open(path, [:write, :exclusive, :binary]) do
      result =
        with :ok <- File.chmod(path, 0o600), do: IO.binwrite(file, value)

      :ok = File.close(file)

      case result do
        :ok ->
          {:ok, path}

        error ->
          File.rm(path)
          error
      end
    end
  end
end
