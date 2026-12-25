defmodule Helyx.Session.Input do
  @moduledoc false

  alias Helyx.Message

  @max_text_bytes 4 * 1_048_576

  @spec max_text_bytes() :: pos_integer()
  def max_text_bytes, do: @max_text_bytes

  # Reject NUL bytes because cwd is passed to OS subprocesses.
  @spec cwd(term()) :: {:ok, String.t()} | {:error, :invalid_cwd}
  def cwd(cwd) when is_binary(cwd) do
    if String.valid?(cwd) and not String.contains?(cwd, <<0>>),
      do: {:ok, cwd},
      else: {:error, :invalid_cwd}
  end

  def cwd(_cwd), do: {:error, :invalid_cwd}

  @spec optional_cwd(term()) :: {:ok, String.t() | nil} | {:error, :invalid_cwd}
  def optional_cwd(nil), do: {:ok, nil}
  def optional_cwd(cwd), do: cwd(cwd)

  @spec cwd_option(keyword()) :: {:ok, String.t() | nil} | {:error, :invalid_cwd}
  def cwd_option(opts), do: opts |> Keyword.get(:cwd) |> optional_cwd()

  @spec sessions_dir(Helyx.Core.name(), keyword()) ::
          {:ok, String.t() | nil} | {:error, {:invalid_option, :sessions_dir}}
  def sessions_dir(core, opts) do
    case opts[:sessions_dir] do
      nil ->
        {:ok, nil}

      dir ->
        if dir == Helyx.Core.config(core, :sessions_dir),
          do: {:ok, dir},
          else: {:error, {:invalid_option, :sessions_dir}}
    end
  end

  @spec provider_opts(keyword()) :: {:ok, keyword()} | {:error, :invalid_provider_opts}
  def provider_opts(opts) do
    provider_opts = Keyword.get(opts, :provider_opts, [])

    if Keyword.keyword?(provider_opts),
      do: {:ok, provider_opts},
      else: {:error, :invalid_provider_opts}
  end

  @permission_modes [:supervised, :auto_accept_edits, :auto, :full_access]
  @interaction_modes [:default, :plan]
  @permission_order %{supervised: 0, auto_accept_edits: 1, auto: 2, full_access: 3}
  @interaction_order %{plan: 0, default: 1}

  @doc false
  def permission_modes, do: @permission_modes

  @doc false
  def interaction_modes, do: @interaction_modes

  # Absent keys keep `base`, so a start gives the defaults and `set_mode` keeps the current modes.
  @spec modes(keyword(), map()) :: {:ok, map()} | {:error, :invalid_mode}
  def modes(opts, base \\ %{permission_mode: :full_access, interaction_mode: :default}) do
    permission = Keyword.get(opts, :permission_mode, base.permission_mode)
    interaction = Keyword.get(opts, :interaction_mode, base.interaction_mode)
    effort = Keyword.get(opts, :effort, Map.get(base, :effort))

    if permission in @permission_modes and interaction in @interaction_modes and effort?(effort),
      do: {:ok, %{permission_mode: permission, interaction_mode: interaction, effort: effort}},
      else: {:error, :invalid_mode}
  end

  @spec strictest_modes(map(), map()) :: map()
  def strictest_modes(a, b) do
    %{
      permission_mode:
        if(@permission_order[a.permission_mode] <= @permission_order[b.permission_mode],
          do: a.permission_mode,
          else: b.permission_mode
        ),
      interaction_mode:
        if(@interaction_order[a.interaction_mode] <= @interaction_order[b.interaction_mode],
          do: a.interaction_mode,
          else: b.interaction_mode
        ),
      effort: Map.get(a, :effort)
    }
  end

  @spec modes_at_most?(map(), map() | nil) :: boolean()
  def modes_at_most?(_current, nil), do: true

  def modes_at_most?(current, at_most) do
    perm_ok? =
      case Map.get(at_most, :permission_mode) do
        nil -> true
        cap -> @permission_order[current.permission_mode] <= @permission_order[cap]
      end

    inter_ok? =
      case Map.get(at_most, :interaction_mode) do
        nil -> true
        cap -> @interaction_order[current.interaction_mode] <= @interaction_order[cap]
      end

    perm_ok? and inter_ok?
  end

  @spec at_most(keyword()) :: {:ok, map() | nil} | {:error, :invalid_mode}
  def at_most(opts) do
    case Keyword.get(opts, :at_most) do
      nil -> {:ok, nil}
      %{} = map when not is_struct(map) -> check_at_most(map)
      _other -> {:error, :invalid_mode}
    end
  end

  defp check_at_most(map) do
    if Enum.all?(map, &valid_at_most_entry?/1) do
      cleaned = Map.reject(map, fn {_k, v} -> is_nil(v) end)
      {:ok, if(cleaned == %{}, do: nil, else: cleaned)}
    else
      {:error, :invalid_mode}
    end
  end

  defp valid_at_most_entry?({:permission_mode, v}), do: is_nil(v) or v in @permission_modes
  defp valid_at_most_entry?({:interaction_mode, v}), do: is_nil(v) or v in @interaction_modes
  defp valid_at_most_entry?(_entry), do: false

  @max_effort_bytes 32

  @doc false
  @spec effort?(term()) :: boolean()
  def effort?(nil), do: true

  def effort?(effort),
    do: is_binary(effort) and byte_size(effort) in 1..@max_effort_bytes and String.valid?(effort)

  @spec start_options(Helyx.Core.name(), keyword()) ::
          {:ok, map() | nil, [String.t()] | nil, module() | nil, pos_integer() | nil}
          | {:error,
             :invalid_parent
             | :invalid_tools
             | :invalid_model_context
             | :invalid_max_output_tokens}
  def start_options(core, opts) do
    with {:ok, parent} <- parent(opts[:parent]),
         {:ok, names} <- tools_option(opts[:tools]),
         {:ok, model_context} <- model_context(core, opts[:model_context]),
         {:ok, limit} <- max_output_tokens(opts[:max_output_tokens]),
         do: {:ok, parent, names, model_context, limit}
  end

  @max_call_id_bytes 256

  @doc false
  @spec parent(term()) :: {:ok, Helyx.Sessions.Live.parent()} | {:error, :invalid_parent}
  def parent(nil), do: {:ok, nil}

  def parent(%{session_id: session_id, call_id: call_id} = parent)
      when map_size(parent) == 2,
      do: parent?(session_id, call_id)

  def parent(_parent), do: {:error, :invalid_parent}

  defp parent?(session_id, call_id)
       when is_binary(call_id) and byte_size(call_id) in 1..@max_call_id_bytes do
    if Helyx.Session.Id.valid?(session_id) and String.valid?(call_id),
      do: {:ok, %{session_id: session_id, call_id: call_id}},
      else: {:error, :invalid_parent}
  end

  defp parent?(_session_id, _call_id), do: {:error, :invalid_parent}

  @spec tools_option(term()) :: {:ok, [String.t()] | nil} | {:error, :invalid_tools}
  def tools_option(nil), do: {:ok, nil}

  def tools_option(names) when is_list(names) do
    if not List.improper?(names) and Enum.all?(names, &(is_binary(&1) and String.valid?(&1))),
      do: {:ok, names},
      else: {:error, :invalid_tools}
  end

  def tools_option(_names), do: {:error, :invalid_tools}

  @spec narrow_tools([String.t()] | nil, [String.t()] | nil) :: [String.t()] | nil
  def narrow_tools(nil, requested), do: requested
  def narrow_tools(saved, nil), do: saved
  def narrow_tools(saved, requested), do: Enum.filter(saved, &(&1 in requested))

  @spec exclude_tools(keyword()) :: {:ok, [String.t()]} | {:error, :invalid_tools}
  def exclude_tools(opts) do
    case Keyword.get(opts, :exclude_tools, []) do
      list when is_list(list) ->
        if not List.improper?(list) and Enum.all?(list, &(is_binary(&1) and String.valid?(&1))),
          do: {:ok, list},
          else: {:error, :invalid_tools}

      _other ->
        {:error, :invalid_tools}
    end
  end

  defp model_context(_core, nil), do: {:ok, nil}

  defp model_context(core, module) do
    if module in Helyx.Core.plugins(core, Helyx.ModelContext),
      do: {:ok, module},
      else: {:error, :invalid_model_context}
  end

  @max_output_tokens 2_147_483_647

  @doc false
  @spec max_output_tokens() :: pos_integer()
  def max_output_tokens, do: @max_output_tokens

  @spec max_output_tokens_option(term()) ::
          {:ok, pos_integer() | nil} | {:error, :invalid_max_output_tokens}
  def max_output_tokens_option(limit), do: max_output_tokens(limit)

  defp max_output_tokens(nil), do: {:ok, nil}

  defp max_output_tokens(limit) when is_integer(limit) and limit in 1..@max_output_tokens,
    do: {:ok, limit}

  defp max_output_tokens(_limit), do: {:error, :invalid_max_output_tokens}

  def tools(core, only, opts \\ []) do
    exclude = Keyword.get(opts, :exclude, [])
    no_sources? = Keyword.get(opts, :no_sources?, false)
    plugins = Helyx.Core.plugins(core, Helyx.Tool)

    sources =
      if only != nil or no_sources?, do: [], else: Enum.filter(plugins, &Helyx.Tool.source?/1)

    labelled = for source <- sources, do: {source, %{name: inspect(source)}}

    with {:ok, tools} <- Helyx.Tool.specs(core, only),
         tools = Enum.reject(tools, fn {_mod, spec} -> spec.name in exclude end),
         :ok <- Helyx.Tool.check_available(tools ++ labelled),
         do: {:ok, tools, sources}
  end

  @spec resolve_model(Helyx.Core.name(), String.t()) ::
          {:ok,
           {Helyx.ModelRef.t(),
            %{module: module(), max_output_tokens?: boolean(), native_tools?: boolean()}}}
          | {:error, Helyx.Session.model_error()}
  def resolve_model(core, string) do
    with {:ok, ref} <- Helyx.ModelRef.parse(string),
         {:ok, info} <- Helyx.Core.resolve_provider(core, ref.provider),
         do: {:ok, {ref, info}}
  end

  @spec model(Helyx.Core.name(), String.t(), keyword()) ::
          {:ok, {Helyx.ModelRef.t(), module()}} | {:error, Helyx.Session.model_error()}
  def model(core, string, opts \\ []) when is_list(opts) do
    max_tokens = Keyword.get(opts, :max_output_tokens)
    tools_restricted? = Keyword.get(opts, :tools_restricted?, false)

    with {:ok, {ref, info}} <- resolve_model(core, string),
         :ok <- limit(max_tokens == nil or info.max_output_tokens?, ref.provider),
         :ok <- check_tools_support(tools_restricted?, info.native_tools?, ref.provider),
         do: {:ok, {ref, info.module}}
  end

  @spec check_tools_support(boolean(), boolean(), String.t()) ::
          :ok | {:error, {:tools_limit_unsupported, String.t()}}
  def check_tools_support(true, true, id), do: {:error, {:tools_limit_unsupported, id}}
  def check_tools_support(_restricted?, _native?, _id), do: :ok

  @spec limit(boolean(), String.t()) ::
          :ok | {:error, {:max_output_tokens_unsupported, String.t()}}
  def limit(true, _id), do: :ok
  def limit(false, id), do: {:error, {:max_output_tokens_unsupported, id}}

  @spec origin(keyword()) :: {:ok, Message.origin()} | {:error, :invalid_origin}
  def origin(opts), do: opts |> Keyword.drop([:at_most]) |> only_origin()

  defp only_origin([]), do: {:ok, %{kind: :user, id: nil}}

  defp only_origin(origin: %{kind: :product} = origin),
    do: if(Message.origin?(origin), do: {:ok, origin}, else: {:error, :invalid_origin})

  defp only_origin(_opts), do: {:error, :invalid_origin}

  # Check byte size before scanning UTF-8.
  @spec text(binary()) :: :ok | {:error, :text_too_large | :invalid_utf8}
  def text(text) when byte_size(text) > @max_text_bytes, do: {:error, :text_too_large}
  def text(text), do: if(String.valid?(text), do: :ok, else: {:error, :invalid_utf8})

  @spec json_object(term(), pos_integer(), pos_integer() | :infinity) :: :ok | :error
  def json_object(value, max, max_depth \\ :infinity)

  def json_object(value, max, max_depth) when is_map(value) do
    case size(value, max, 0, max_depth) do
      left when is_integer(left) and left >= 0 -> :ok
      _error_or_past -> :error
    end
  end

  def json_object(_value, _max, _max_depth), do: :error

  defp size(_value, left, _depth, _max_depth) when left < 0, do: :error
  defp size(value, _left, _depth, _max_depth) when is_struct(value), do: :error

  # Short-circuit before scanning or encoding strings already over the remaining budget.
  defp size(value, left, _depth, _max_depth) when is_binary(value) do
    if byte_size(value) + 2 <= left and String.valid?(value),
      do: left - byte_size(JSON.encode!(value)),
      else: :error
  end

  # Reject big integers before encoding (quadratic in digit count).
  defp size(value, left, _depth, _max_depth)
       when is_number(value) or is_boolean(value) or is_nil(value),
       do:
         if(Message.big_integer?(value), do: :error, else: left - byte_size(JSON.encode!(value)))

  defp size(_value, _left, depth, max_depth) when is_integer(max_depth) and depth >= max_depth,
    do: :error

  defp size(value, left, depth, max_depth) when is_list(value),
    do: items(value, left - 2, 0, depth + 1, max_depth)

  defp size(value, left, depth, max_depth) when is_map(value),
    do: pairs(:maps.next(:maps.iterator(value)), left - 2, 0, depth + 1, max_depth)

  defp size(_value, _left, _depth, _max_depth), do: :error

  defp items([], left, _comma, _depth, _max_depth), do: left

  defp items([value | rest], left, comma, depth, max_depth) do
    with left when is_integer(left) <- size(value, left - comma, depth, max_depth),
         do: items(rest, left, 1, depth, max_depth)
  end

  defp items(_improper_tail, _left, _comma, _depth, _max_depth), do: :error

  # Stream map via iterator to avoid allocating a pair list.
  defp pairs(:none, left, _comma, _depth, _max_depth), do: left

  defp pairs({key, value, next}, left, comma, depth, max_depth) when is_binary(key) do
    with left when is_integer(left) <- size(key, left - comma - 1, depth, max_depth),
         left when is_integer(left) <- size(value, left, depth, max_depth),
         do: pairs(:maps.next(next), left, 1, depth, max_depth)
  end

  defp pairs(_pair, _left, _comma, _depth, _max_depth), do: :error
end
