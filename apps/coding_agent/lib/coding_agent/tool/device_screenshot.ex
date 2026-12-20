defmodule CodingAgent.Tool.DeviceScreenshot do
  @moduledoc """
  The tool `device_screenshot`: asks a Device Node for a screenshot of one
  of its devices through `CodingAgent.Node.Registry`. When the node answers with a
  JSON object that has a `"path"` or `"url"`, the result carries a `media` UI
  block (`Helyx.UIBlocks.media/2`, ADR 0011) for the clients; any other
  answer is returned as text.
  """

  @behaviour Helyx.Tool

  alias CodingAgent.Tool.DeviceCall
  alias Helyx.Tool.Args

  @default_mime "image/png"

  @impl true
  def name, do: "device_screenshot"

  @impl true
  def description do
    "Take a screenshot of a device on a device node. Get node_id and device_id from device_list."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "node_id" => %{"type" => "string", "description" => "The device node, from device_list"},
        "device_id" => %{"type" => "string", "description" => "The device on that node"}
      },
      "required" => ["node_id", "device_id"]
    }
  end

  @impl true
  def run(args, cwd), do: run(args, cwd, [])

  @doc """
  Runs the tool. Options: `:registry` (default `CodingAgent.Node.Registry`) and
  `:timeout_ms`, passed to `CodingAgent.Node.Registry.invoke/5`.
  """
  @spec run(map(), String.t(), keyword()) ::
          {:ok, String.t()} | {:ok, String.t(), [Helyx.UIBlock.t()]} | {:error, String.t()}
  def run(args, _cwd, opts) do
    with {:ok, args} <- Args.check(args, parameters()),
         {:ok, text} <- DeviceCall.invoke("device_screenshot", args, opts) do
      result(text)
    else
      {:error, text} -> {:error, "device_screenshot: " <> text}
    end
  end

  # The node is external: take only well-typed fields from its answer.
  defp result(text) do
    with {:ok, %{} = shot} <- Helyx.JSON.decode(text),
         [_ | _] = where <- fields(shot, [:path, :url], &is_binary/1) do
      opts =
        where ++ fields(shot, [:alt], &is_binary/1) ++ fields(shot, [:width, :height], &size?/1)

      mime = if is_binary(shot["mime"]), do: shot["mime"], else: @default_mime
      block = Helyx.UIBlocks.media(mime, opts)
      {:ok, block["text"], [block]}
    else
      _ -> {:ok, text}
    end
  end

  defp fields(shot, keys, valid?) do
    for key <- keys, value = shot[Atom.to_string(key)], valid?.(value), do: {key, value}
  end

  defp size?(value), do: is_integer(value) and value > 0
end
