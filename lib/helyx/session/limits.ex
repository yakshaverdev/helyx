defmodule Helyx.Session.Limits do
  @moduledoc false
  # Non-secret execution-limit policy (`tools`, `permission_mode`,
  # `interaction_mode`, `max_output_tokens`, `providers`). Nil means unrestricted.

  alias Helyx.Session.Input

  defstruct [:tools, :permission_mode, :interaction_mode, :max_output_tokens, :providers]

  @type t :: %__MODULE__{
          tools: [String.t()] | nil,
          permission_mode: Helyx.Session.permission_mode() | nil,
          interaction_mode: Helyx.Session.interaction_mode() | nil,
          max_output_tokens: pos_integer() | nil,
          providers: [String.t()] | nil
        }

  @type live_env :: %{
          tools: [String.t()] | nil,
          sources?: boolean(),
          permission_mode: Helyx.Session.permission_mode(),
          interaction_mode: Helyx.Session.interaction_mode(),
          max_output_tokens: pos_integer() | nil,
          provider_id: String.t(),
          native_tools?: boolean()
        }

  @perm_rank %{supervised: 0, auto_accept_edits: 1, auto: 2, full_access: 3}
  @inter_rank %{plan: 0, default: 1}
  @perm_strings Map.new(@perm_rank, fn {k, _} -> {Atom.to_string(k), k} end)
  @inter_strings Map.new(@inter_rank, fn {k, _} -> {Atom.to_string(k), k} end)
  @keys [:tools, :permission_mode, :interaction_mode, :max_output_tokens, :providers]
  @string_keys Enum.map(@keys, &Atom.to_string/1)

  def from_start(tools, perm, inter, max_tokens, providers) do
    %__MODULE__{
      tools: norm(tools),
      permission_mode: if(perm == :full_access, do: nil, else: perm),
      interaction_mode: if(inter == :default, do: nil, else: inter),
      max_output_tokens: max_tokens,
      providers: norm(providers)
    }
  end

  def parse(nil), do: {:ok, nil}
  def parse(%__MODULE__{} = limits), do: {:ok, limits}

  def parse(opts) when is_list(opts) do
    if Keyword.keyword?(opts) and Enum.all?(Keyword.keys(opts), &(&1 in @keys)),
      do: build(Map.new(opts)),
      else: {:error, :invalid_limits}
  end

  def parse(opts) when is_map(opts) and not is_struct(opts) do
    if Enum.all?(Map.keys(opts), &(&1 in @keys)),
      do: build(opts),
      else: {:error, :invalid_limits}
  end

  def parse(_other), do: {:error, :invalid_limits}

  def from_resume(opts) do
    with {:ok, tools} <- validate_names(opts[:tools], :invalid_tools, true),
         {:ok, perm} <- validate_enum(opts[:permission_mode], @perm_rank, :invalid_mode),
         {:ok, inter} <- validate_enum(opts[:interaction_mode], @inter_rank, :invalid_mode),
         {:ok, max_tokens} <- validate_tokens(opts[:max_output_tokens]),
         {:ok, providers} <- validate_providers(opts[:providers]),
         true <-
           is_boolean(Keyword.get(opts, :require_limits, false)) || {:error, :invalid_limits} do
      limits = %__MODULE__{
        tools: tools,
        permission_mode: perm,
        interaction_mode: inter,
        max_output_tokens: max_tokens,
        providers: providers
      }

      {:ok, limits, Keyword.get(opts, :require_limits, false)}
    end
  end

  def validate_providers(value), do: validate_names(value, :invalid_providers, false)

  def narrow(nil, nil), do: %__MODULE__{}
  def narrow(nil, %__MODULE__{} = b), do: b
  def narrow(%__MODULE__{} = a, nil), do: a

  def narrow(%__MODULE__{} = a, %__MODULE__{} = b) do
    %__MODULE__{
      tools: narrow_list(a.tools, b.tools),
      permission_mode: stricter(a.permission_mode, b.permission_mode, @perm_rank),
      interaction_mode: stricter(a.interaction_mode, b.interaction_mode, @inter_rank),
      max_output_tokens: narrow_int(a.max_output_tokens, b.max_output_tokens),
      providers: narrow_list(a.providers, b.providers)
    }
  end

  def narrow_tools(a, b), do: narrow_list(a, b)

  def strictest_modes(a, b) do
    %{
      a
      | permission_mode: stricter(a.permission_mode, b.permission_mode, @perm_rank),
        interaction_mode: stricter(a.interaction_mode, b.interaction_mode, @inter_rank)
    }
  end

  def attach_required(%__MODULE__{} = limits, true),
    do: if(unrestricted?(limits), do: nil, else: limits)

  def attach_required(%__MODULE__{} = limits, false) do
    req = %__MODULE__{
      tools: limits.tools,
      max_output_tokens: limits.max_output_tokens,
      providers: limits.providers
    }

    if unrestricted?(req), do: nil, else: req
  end

  def unrestricted?(nil), do: true

  def unrestricted?(%__MODULE__{} = l),
    do:
      is_nil(l.tools) and is_nil(l.permission_mode) and is_nil(l.interaction_mode) and
        is_nil(l.max_output_tokens) and is_nil(l.providers)

  def satisfies?(_live, nil), do: true

  def satisfies?(live, %__MODULE__{} = req) do
    tools_ok?(live, req.tools) and
      rank_ok?(live.permission_mode, req.permission_mode, @perm_rank) and
      rank_ok?(live.interaction_mode, req.interaction_mode, @inter_rank) and
      (is_nil(req.max_output_tokens) or
         (not is_nil(live.max_output_tokens) and live.max_output_tokens <= req.max_output_tokens)) and
      (is_nil(req.providers) or live.provider_id in req.providers)
  end

  def check_provider(%__MODULE__{providers: allowed}, id) when is_list(allowed),
    do: if(id in allowed, do: :ok, else: {:error, {:provider_not_allowed, id}})

  def check_provider(_limits, _id), do: :ok

  def check_tools_support(%__MODULE__{tools: tools}, true, id) when is_list(tools),
    do: {:error, {:tools_limit_unsupported, id}}

  def check_tools_support(_limits, _native?, _id), do: :ok

  def to_json_map(nil), do: nil

  def to_json_map(%__MODULE__{} = l) do
    map =
      for {k, v} <- [
            {"tools", l.tools},
            {"permission_mode", l.permission_mode && Atom.to_string(l.permission_mode)},
            {"interaction_mode", l.interaction_mode && Atom.to_string(l.interaction_mode)},
            {"max_output_tokens", l.max_output_tokens},
            {"providers", l.providers}
          ],
          not is_nil(v),
          into: %{},
          do: {k, v}

    if map_size(map) == 0, do: nil, else: map
  end

  def encode(limits) do
    with %{} = map <- to_json_map(limits), do: JSON.encode!(map)
  end

  def decode(nil), do: {:ok, %__MODULE__{}}

  def decode(json) when is_binary(json) do
    case decode_unique_json(json) do
      {:ok, map} when is_map(map) -> decode(map)
      _ -> {:error, :invalid_limits}
    end
  end

  def decode(map) when is_map(map) and not is_struct(map) do
    with true <- Enum.all?(Map.keys(map), &(&1 in @string_keys)),
         true <- Enum.all?(Map.values(map), &(not is_nil(&1))),
         {:ok, perm} <- decode_enum(map["permission_mode"], @perm_strings),
         {:ok, inter} <- decode_enum(map["interaction_mode"], @inter_strings),
         {:ok, limits} <-
           build(%{
             tools: map["tools"],
             permission_mode: perm,
             interaction_mode: inter,
             max_output_tokens: map["max_output_tokens"],
             providers: map["providers"]
           }) do
      {:ok, limits}
    else
      _ -> {:error, :invalid_limits}
    end
  end

  def decode(_other), do: {:error, :invalid_limits}

  def decode_unique_json(json) when is_binary(json) do
    push = fn key, val, acc ->
      if List.keymember?(acc, key, 0), do: throw(:duplicate_key), else: [{key, val} | acc]
    end

    case JSON.decode(json, nil, object_push: push) do
      {value, nil, ""} -> {:ok, value}
      _ -> :error
    end
  catch
    :throw, :duplicate_key -> :error
    :error, _ -> :error
  end

  defp build(map) do
    with {:ok, tools} <- validate_names(Map.get(map, :tools), :invalid_tools, true),
         {:ok, perm} <- validate_enum(Map.get(map, :permission_mode), @perm_rank, :invalid_mode),
         {:ok, inter} <-
           validate_enum(Map.get(map, :interaction_mode), @inter_rank, :invalid_mode),
         {:ok, max_tokens} <- validate_tokens(Map.get(map, :max_output_tokens)),
         {:ok, providers} <- validate_providers(Map.get(map, :providers)) do
      {:ok,
       %__MODULE__{
         tools: tools,
         permission_mode: perm,
         interaction_mode: inter,
         max_output_tokens: max_tokens,
         providers: providers
       }}
    else
      _ -> {:error, :invalid_limits}
    end
  end

  defp validate_names(nil, _err, _allow_empty?), do: {:ok, nil}

  defp validate_names(list, err, allow_empty?) when is_list(list) do
    valid? =
      not List.improper?(list) and
        Enum.all?(list, &(is_binary(&1) and String.valid?(&1) and (allow_empty? or &1 != "")))

    if valid?, do: {:ok, norm(list)}, else: {:error, err}
  end

  defp validate_names(_other, err, _allow_empty?), do: {:error, err}

  defp validate_enum(nil, _ranks, _err), do: {:ok, nil}

  defp validate_enum(val, ranks, err),
    do: if(Map.has_key?(ranks, val), do: {:ok, val}, else: {:error, err})

  defp decode_enum(nil, _table), do: {:ok, nil}

  defp decode_enum(val, table) when is_binary(val),
    do: with(:error <- Map.fetch(table, val), do: {:error, :invalid_limits})

  defp decode_enum(_other, _table), do: {:error, :invalid_limits}

  defp validate_tokens(nil), do: {:ok, nil}

  defp validate_tokens(n) when is_integer(n),
    do:
      if(n in 1..Input.max_output_tokens(),
        do: {:ok, n},
        else: {:error, :invalid_max_output_tokens}
      )

  defp validate_tokens(_other), do: {:error, :invalid_max_output_tokens}

  defp norm(nil), do: nil
  defp norm(list), do: list |> Enum.uniq() |> Enum.sort()

  defp narrow_list(nil, b), do: b
  defp narrow_list(a, nil), do: a
  defp narrow_list(a, b), do: Enum.filter(a, &(&1 in b))

  defp stricter(nil, b, _ranks), do: b
  defp stricter(a, nil, _ranks), do: a
  defp stricter(a, b, ranks), do: if(Map.fetch!(ranks, a) <= Map.fetch!(ranks, b), do: a, else: b)

  defp narrow_int(nil, b), do: b
  defp narrow_int(a, nil), do: a
  defp narrow_int(a, b), do: min(a, b)

  defp tools_ok?(_live, nil), do: true
  defp tools_ok?(%{native_tools?: true}, _req), do: false
  defp tools_ok?(%{sources?: true}, _req), do: false
  defp tools_ok?(%{tools: nil}, _req), do: false
  defp tools_ok?(%{tools: live}, req), do: Enum.all?(live, &(&1 in req))

  defp rank_ok?(_live, nil, _ranks), do: true
  defp rank_ok?(live, req, ranks), do: Map.fetch!(ranks, live) <= Map.fetch!(ranks, req)
end
