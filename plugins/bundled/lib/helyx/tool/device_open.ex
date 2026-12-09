defmodule Helyx.Tool.DeviceOpen do
  @moduledoc """
  The tool `device_open`: asks a Device Node to open one of its devices,
  and optionally an app on it, by calling the node's own `device_open` tool
  through `Helyx.Node.Registry`.
  """

  @behaviour Helyx.Tool

  alias Helyx.Tool.{Args, DeviceCall}

  @impl true
  def name, do: "device_open"

  @impl true
  def description do
    "Open a device (simulator, emulator, phone) on a device node, optionally launching an app. " <>
      "Get node_id and device_id from device_list."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "node_id" => %{"type" => "string", "description" => "The device node, from device_list"},
        "device_id" => %{"type" => "string", "description" => "The device on that node"},
        "app" => %{"type" => "string", "description" => "An app to open on the device"}
      },
      "required" => ["node_id", "device_id"]
    }
  end

  @impl true
  def run(args, cwd), do: run(args, cwd, [])

  @doc """
  Runs the tool. Options: `:registry` (default `Helyx.Node.Registry`) and
  `:timeout_ms`, passed to `Helyx.Node.Registry.invoke/5`.
  """
  @spec run(map(), String.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def run(args, _cwd, opts) do
    with {:ok, args} <- Args.check(args, parameters()),
         {:ok, text} <- DeviceCall.invoke("device_open", args, opts) do
      {:ok, text}
    else
      {:error, text} -> {:error, "device_open: " <> text}
    end
  end
end
