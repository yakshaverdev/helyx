defmodule Helyx.Session.ToolSpecs do
  @moduledoc false

  alias Helyx.Session.Input

  def specs(core, only) do
    with {:ok, tools} <- validate_fixed(fixed(core)),
         do: {:ok, Enum.sort_by(keep(tools, only), fn {_tool, spec} -> spec.name end)}
  end

  @doc false
  def validate_fixed(tool_modules) do
    result =
      Enum.reduce_while(tool_modules, {:ok, []}, fn tool, {:ok, acc} ->
        case checked_spec(tool) do
          {:ok, spec} -> {:cont, {:ok, [{tool, spec} | acc]}}
          error -> {:halt, error}
        end
      end)

    with {:ok, tools} <- result,
         :ok <- check_unique(tools),
         do: {:ok, tools}
  end

  defp fixed(core), do: Enum.reject(Helyx.Core.plugins(core, Helyx.Tool), &Helyx.Tool.source?/1)

  defp keep(tools, nil), do: tools
  defp keep(tools, only), do: Enum.filter(tools, fn {_tool, spec} -> spec.name in only end)

  defp checked_spec(tool) do
    spec = %{name: tool.name(), description: tool.description(), parameters: tool.parameters()}

    cond do
      not name?(spec.name) ->
        {:error, {:bad_tool_spec, inspect(tool)}}

      spec_error(spec.description, spec.parameters) != nil ->
        {:error, {:bad_tool_spec, spec.name}}

      true ->
        {:ok, spec}
    end
  end

  defp check_unique(tools) do
    names = Enum.map(tools, fn {_tool, spec} -> spec.name end)

    case names -- Enum.uniq(names) do
      [] -> :ok
      [dup | _] -> {:error, {:duplicate_tool_name, dup}}
    end
  end

  @max_description_bytes 4_096
  @max_parameters_bytes 16_384

  @doc false
  @spec spec_error(term(), term()) :: String.t() | nil
  def spec_error(description, parameters) do
    cond do
      not text?(description, @max_description_bytes) ->
        "a description that is not UTF-8 of at most #{@max_description_bytes} bytes"

      Input.json_object(parameters, @max_parameters_bytes) != :ok ->
        "parameters that are not a JSON object of at most #{@max_parameters_bytes} bytes"

      true ->
        nil
    end
  end

  defp text?(value, max),
    do: is_binary(value) and byte_size(value) <= max and String.valid?(value)

  # 52 bytes leaves room for the 12-byte "mcp__helyx__" harness prefix within a 64-byte provider limit.
  @name_pattern ~r/\A[A-Za-z0-9_-]{1,52}\z/

  def name?(value), do: is_binary(value) and Regex.match?(@name_pattern, value)

  def check_available(tools) do
    Enum.find_value(tools, :ok, fn {tool, spec} ->
      case run_check(tool) do
        :ok -> nil
        {:error, reason} -> {:error, {:tool_unavailable, spec.name, reason}}
      end
    end)
  end

  defp run_check(tool) do
    if function_exported?(tool, :check, 0), do: checked_result(tool.check()), else: :ok
  end

  defp checked_result(:ok), do: :ok

  defp checked_result({:error, reason} = error) when is_binary(reason) do
    true = String.valid?(reason)
    error
  end

  def concurrent(tools),
    do: MapSet.new(for {tool, spec} <- tools, concurrent?(tool), do: spec.name)

  defp concurrent?(tool) do
    if function_exported?(tool, :concurrent?, 0) do
      concurrent? = tool.concurrent?()
      true = is_boolean(concurrent?)
      concurrent?
    else
      false
    end
  end

  @doc false
  def output_schema(tool) do
    if function_exported?(tool, :output_schema, 0) do
      schema = tool.output_schema()

      if Input.json_object(schema, @max_parameters_bytes) == :ok,
        do: schema,
        else: nil
    else
      nil
    end
  end
end
