defmodule Helyx.Transport.WebSocket.Extension do
  @moduledoc """
  Adds product operations and optional start parameters to a WebSocket listener.
  Supply a module (options default to `[]`) or `{module, options}` in `:extensions`.
  Product extensions should implement `id/0` so clients can detect them in
  `welcome.extensions` without probing `unknown_op`.
  Casters must be pure. They run in the connection before authorization.
  A configured authority must grant the declared access before the worker runs.
  Without an authority, all authenticated connections have full access.
  """

  alias Helyx.Transport.WebSocket.{Bounds, Ops, ProductExtensions}

  @max_deadline_ms 300_000
  @max_advertised 64
  @name_rule ~r/\A[a-z0-9_]{1,64}\z/
  @reserved_ids ~w(push)
  @reserved_product_ids ~w(push product_control changes mobile_ota)
  @reserved_product_prefixes ~w(product. changes. mobile. pair. hub. push. records.)
  @max_registered @max_advertised - length(@reserved_ids)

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
          | :after
          | :effort
          | :permission_mode
          | :interaction_mode
          | :name
          | caster()
  @type env :: %{core: Helyx.Core.name()}
  @type op_spec :: %{
          optional(:slot?) => boolean(),
          optional(:deadline) => pos_integer(),
          params: %{String.t() => {:required | :optional, kind()}},
          access: access()
        }

  @doc "Optional wire capability name advertised in `welcome.extensions` (1–64 bytes of `a-z`, `0-9`, `_`)."
  @callback id() :: String.t()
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
  @optional_callbacks id: 0, start_params: 1, prepare_start: 3

  @doc false
  def index(entries) do
    if is_list(entries) do
      base_start = Ops.start_params()

      initial = %{
        ops: %{},
        start_params: base_start,
        extra_start_params: %{},
        hooks: [],
        names: []
      }

      indexed = Enum.reduce(entries, initial, &register/2)
      validate(length(indexed.names) <= @max_registered)
      {:ok, %{indexed | names: Enum.sort(indexed.names)}}
    else
      {:error, :invalid_options}
    end
  catch
    :invalid_extension -> {:error, :invalid_options}
  end

  @doc false
  def index_product(entries) do
    with {:ok, indexed} <- index(entries) do
      bad_id? = Enum.any?(indexed.names, &(&1 in @reserved_product_ids))

      bad_op? =
        Enum.any?(Map.keys(indexed.ops), fn op ->
          Enum.any?(@reserved_product_prefixes, &String.starts_with?(op, &1))
        end)

      if bad_id? or bad_op?, do: {:error, :reserved_extension}, else: {:ok, indexed}
    end
  rescue
    e -> {:error, {:wire_extensions_callback_failed, e}}
  catch
    kind, reason -> {:error, {:wire_extensions_callback_failed, {kind, reason}}}
  end

  @doc false
  def advertised(%{core: core, extensions: %{names: names}} = state) do
    dynamic =
      case ProductExtensions.get(core) do
        {_gen, %{names: dyn_names}} -> dyn_names
        nil -> []
      end

    base =
      if(state.push != nil, do: ["push" | names], else: names)
      |> Enum.uniq()
      |> Enum.sort()

    # Reserve welcome.extensions capacity for static capabilities first so
    # dynamic product extensions can never displace server/static IDs.
    budget = max(@max_advertised - length(base), 0)

    extra =
      (dynamic -- base)
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.take(budget)

    Enum.sort(base ++ extra)
  end

  @doc false
  def resolve_op(%{core: core, extensions: %{ops: static_ops}}, op) do
    case Map.get(static_ops, op) do
      nil -> resolve_dynamic_op(core, op)
      spec -> {:static, spec}
    end
  end

  defp resolve_dynamic_op(core, op) do
    case ProductExtensions.lookup(core) do
      {:ok, gen, %{ops: dyn_ops}} ->
        case Map.fetch(dyn_ops, op) do
          {:ok, spec} -> {:dynamic, gen, spec}
          :error -> nil
        end

      :reloading ->
        :reloading

      nil ->
        nil
    end
  end

  @doc false
  def merged_start(%{core: core, extensions: static}) do
    case ProductExtensions.get(core) do
      nil ->
        {static, nil}

      {gen, dynamic} ->
        # Static start_params win on key collisions so products cannot shadow built-in/static params.
        merged = %{
          static
          | start_params: Map.merge(dynamic.extra_start_params, static.start_params),
            hooks: static.hooks ++ dynamic.hooks
        }

        {merged, gen}
    end
  end

  defp register(mod, table) when is_atom(mod), do: register({mod, []}, table)

  defp register({mod, opts}, table) when is_atom(mod) do
    validate(extension?(mod))
    names = register_id(mod, table.names)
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

    %{
      ops: ops,
      start_params: Map.merge(table.start_params, params),
      extra_start_params: Map.merge(table.extra_start_params, params),
      hooks: hooks,
      names: names
    }
  end

  defp register(_, _), do: throw(:invalid_extension)

  defp register_id(mod, names) do
    if function_exported?(mod, :id, 0) do
      id = mod.id()

      validate(
        is_binary(id) and Regex.match?(@name_rule, id) and id not in @reserved_ids and
          id not in names
      )

      [id | names]
    else
      names
    end
  end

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
               type in ~w(string strings int bool object session origin after effort permission_mode interaction_mode name)a)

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
