defmodule Helyx.Hook.Command do
  @default_limit_ms 60_000

  @moduledoc """
  A hook plugin that runs a command from its config at a point
  (`docs/features/command-hook.md`, ADR 0013 §8).

  The config is the env key `:command_hook` of `helyx_plugins`: a keyword
  list of the points `:before_tool`, `:after_tool`, and `:before_settle`,
  each a keyword list of `command`, `limit_ms`, and, at the two tool points,
  `tools`. Exit 0 is the default answer, or the answer of a JSON object on
  standard output; exit 2 is a deny at `before_tool`, with standard error as
  the reason; any other exit is a failed hook. At most
  #{Helyx.Hook.Command.Run.max_output_bytes()} bytes of each of standard
  output and standard error are kept.
  """

  @behaviour Helyx.Hook

  alias Helyx.Hook.Command.{Answer, Run}

  @points [:before_tool, :after_tool, :before_settle]

  # Return a present `:limit_ms` raw so Core rejects invalid values at startup.
  @impl true
  def limit(point), do: limit(point, %{})

  @impl true
  def limit(point, config) when is_map(config) do
    env = Helyx.PluginConfig.from_map(config, :command_hook)

    with true <- Keyword.keyword?(env),
         config = env[point],
         true <- Keyword.keyword?(config),
         {:ok, ms} <- Keyword.fetch(config, :limit_ms) do
      ms
    else
      _other -> @default_limit_ms
    end
  end

  @impl true
  def before_tool(input), do: run(:before_tool, input, env())

  @impl true
  def after_tool(input), do: run(:after_tool, input, env())

  @impl true
  def before_settle(input), do: run(:before_settle, input, env())

  @impl true
  defdelegate release(handles, mode, deadline), to: Helyx.Watchdog.Group

  defp env, do: Helyx.PluginConfig.get(Helyx.PluginConfig.current_core(), :command_hook)

  @doc false
  def run(point, input, env) do
    case command(env, point, input) do
      {:ok, nil} ->
        Answer.default(point)

      {:ok, command} ->
        point |> Answer.input(input) |> Run.run(command, input.cwd) |> Answer.of(point, input)

      {:error, path} ->
        Answer.fail("its config :command_hook is invalid: #{inspect(path)}")
    end
  end

  defp command(nil, _point, _input), do: {:ok, nil}

  defp command(env, point, input) do
    cond do
      not keyword?(env, @points) -> {:error, [:command_hook]}
      not Keyword.has_key?(env, point) -> {:ok, nil}
      error = point_error(point, env[point]) -> error
      tool?(env[point][:tools], input) -> {:ok, env[point][:command]}
      true -> {:ok, nil}
    end
  end

  defp point_error(point, config) do
    path = [:command_hook, point]

    cond do
      not keyword?(config, keys(point)) ->
        {:error, path}

      not Keyword.has_key?(config, :command) ->
        {:error, path ++ [:command]}

      key = Enum.find_value(config, fn {key, value} -> if not valid?(key, value), do: key end) ->
        {:error, path ++ [key]}

      true ->
        nil
    end
  end

  defp keys(:before_settle), do: [:command, :limit_ms]
  defp keys(_tool_point), do: [:command, :limit_ms, :tools]

  # `--` removes each allowed key once, catching both unknown and duplicate keys.
  defp keyword?(value, keys), do: Keyword.keyword?(value) and Keyword.keys(value) -- keys == []

  defp valid?(:command, command) do
    is_binary(command) and command != "" and String.valid?(command) and
      not String.contains?(command, <<0>>)
  end

  defp valid?(:limit_ms, ms), do: is_integer(ms) and ms in 1..Helyx.Hook.max_limit_ms()//1

  defp valid?(:tools, tools),
    do: is_list(tools) and not List.improper?(tools) and Enum.all?(tools, &is_binary/1)

  defp tool?(nil, _input), do: true
  defp tool?(tools, input), do: input.tool in tools
end
