defmodule Helyx.Transport.WebSocket.Extension do
  @moduledoc """
  Adds product operations and optional start parameters to a WebSocket listener.
  Supply a module (options default to `[]`) or `{module, options}` in `:extensions`.
  Casters must be pure. They run in the connection before authorization.
  A configured authority must grant the declared access before the worker runs.
  Without an authority, all authenticated connections have full access.
  """

  alias Helyx.Transport.WebSocket.{Bounds, Ops}

  @max_deadline_ms 300_000

  @type access :: :credential | :operator | :read | :write
  @type caster :: (term() -> {:ok, term()} | :error)
  @type kind ::
          :string
          | :strings
          | :int
          | :bool
          | :object
          | :session
          | :origin
          | :actor
          | :after
          | :effort
          | :permission_mode
          | :interaction_mode
          | :audio
          | :mime
          | :speech
          | :name
          | caster()
  @type env :: %{core: Helyx.Core.name()}
  @type op_spec :: %{
          optional(:slot?) => boolean(),
          optional(:deadline) => pos_integer(),
          params: %{String.t() => {:required | :optional, kind()}},
          access: access()
        }

  @doc "Declare operations. Read and write require a session string. The encoder slot defaults to false."
  @callback ops(term()) :: %{String.t() => op_spec()}
  @doc "Run with validated values in the request worker."
  @callback run(String.t(), map(), env(), term()) ::
              :ok
              | {:ok, map()}
              | :bad_params
              | {:error, String.t(), String.t()}
              | {:error, atom()}
  @doc "Declare additional optional start parameters."
  @callback start_params(term()) :: %{String.t() => {:optional, kind()}}
  @doc """
  Prepare a start in registration order after authorization. Return the updated
  values (including the effective cwd) and extra reply fields. Only built-in
  keys reach the session. Handle starts without optional parameters too.
  """
  @callback prepare_start(map(), env(), term()) ::
              {:ok, map(), map()} | {:error, String.t(), String.t()}
  @optional_callbacks start_params: 1, prepare_start: 3

  @doc false
  def index(entries, authority) do
    if is_list(entries) and
         (entries == [] or is_nil(authority) or function_exported?(elem(authority, 0), :access, 4)) do
      initial = %{ops: %{}, start_params: Ops.start_params(), hooks: []}
      {:ok, Enum.reduce(entries, initial, &register/2)}
    else
      {:error, :invalid_options}
    end
  catch
    :invalid_extension -> {:error, :invalid_options}
  end

  defp register(mod, table) when is_atom(mod), do: register({mod, []}, table)

  defp register({mod, opts}, table) when is_atom(mod) do
    validate(extension?(mod))
    ops = mod.ops(opts)
    validate(is_map(ops))
    params = if function_exported?(mod, :start_params, 1), do: mod.start_params(opts), else: %{}

    validate(
      params?(params, [:optional]) and
        not Enum.any?(Map.keys(params), &Map.has_key?(table.start_params, &1))
    )

    hooks =
      if function_exported?(mod, :prepare_start, 3),
        do: table.hooks ++ [{mod, opts}],
        else: table.hooks

    ops =
      Enum.reduce(ops, table.ops, fn {name, spec}, acc ->
        validate(
          is_binary(name) and name != "" and not Ops.reserved?(name) and
            not Map.has_key?(acc, name)
        )

        Map.put(acc, name, operation(name, spec, mod, opts))
      end)

    %{ops: ops, start_params: Map.merge(table.start_params, params), hooks: hooks}
  end

  defp register(_, _), do: throw(:invalid_extension)

  defp extension?(mod) do
    Code.ensure_loaded?(mod) and function_exported?(mod, :ops, 1) and
      function_exported?(mod, :run, 4) and
      __MODULE__ in List.flatten(Keyword.get_values(mod.module_info(:attributes), :behaviour))
  end

  defp operation(name, %{access: access, params: params} = spec, mod, opts) do
    validate(params?(params, [:required, :optional]))

    validate(
      access in [:credential, :operator] or
        (access in [:read, :write] and params["session"] == {:required, :string})
    )

    slot = Map.get(spec, :slot?, false)
    deadline = Map.get(spec, :deadline, Bounds.deadline(name))

    validate(
      is_boolean(slot) and is_integer(deadline) and deadline > 0 and deadline <= @max_deadline_ms
    )

    %{module: mod, opts: opts, access: access, params: params, slot?: slot, deadline: deadline}
  end

  defp operation(_, _, _, _), do: throw(:invalid_extension)

  defp params?(params, needs) do
    is_map(params) and
      Enum.all?(params, fn
        {key, {need, type}} ->
          is_binary(key) and need in needs and
            (is_function(type, 1) or
               type in ~w(string strings int bool object session origin actor after effort permission_mode interaction_mode audio mime speech name)a)

        _ ->
          false
      end)
  end

  defp validate(true), do: :ok
  defp validate(false), do: throw(:invalid_extension)

  @doc false
  def prepare(table, values, env) do
    Enum.reduce_while(table.hooks, {:ok, values, %{}}, fn {mod, opts}, {:ok, current, extra} ->
      case mod.prepare_start(current, env, opts) do
        {:ok, updated, fields} -> {:cont, {:ok, updated, Map.merge(extra, fields)}}
        error -> {:halt, error}
      end
    end)
  end
end
