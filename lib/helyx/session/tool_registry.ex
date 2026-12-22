defmodule Helyx.Session.ToolRegistry do
  @moduledoc false
  # Pure registry of fixed tools and dynamic source tool groups for one session.

  alias Helyx.Session.ToolSpecs

  defstruct all_fixed: %{},
            fixed: %{},
            only: nil,
            exclude: [],
            groups: %{},
            announced: %{},
            sources: [],
            activated: [],
            version: 0,
            waiters: %{},
            specs: [],
            tools: %{}

  @type t :: %__MODULE__{
          all_fixed: %{String.t() => {module(), Helyx.Tool.spec(), boolean()}},
          fixed: %{String.t() => {module(), Helyx.Tool.spec(), boolean()}},
          only: [String.t()] | nil,
          exclude: [String.t()],
          groups: %{{module(), String.t()} => %{state: term(), entries: [map()]}},
          announced: %{module() => [String.t()]},
          sources: [module()],
          activated: [String.t()],
          version: non_neg_integer(),
          waiters: %{reference() => {GenServer.from(), reference()}},
          specs: [Helyx.Tool.spec()],
          tools: %{String.t() => {module(), boolean()}}
        }

  @max_groups 64
  @max_group_bytes 64
  @max_entries 1_024
  @max_text_bytes 2_000
  @max_activated 32
  @max_activated_bytes 65_536

  def max_activated, do: @max_activated

  def new(tools, concurrent, sources, only \\ nil, exclude \\ []) do
    fixed =
      Map.new(tools, fn {tool, spec} -> {spec.name, {tool, spec, spec.name in concurrent}} end)

    derive(%__MODULE__{
      all_fixed: fixed,
      fixed: fixed,
      only: only,
      exclude: exclude,
      sources: sources
    })
  end

  def modules(%__MODULE__{} = registry),
    do: Map.new(registry.tools, fn {name, {tool, _concurrent?}} -> {name, tool} end)

  def disable(%__MODULE__{} = registry, disabled) do
    fixed =
      Map.reject(registry.all_fixed, fn {_name, {tool, _spec, _concurrent?}} ->
        MapSet.member?(disabled, tool)
      end)

    sources = Enum.reject(registry.sources, &MapSet.member?(disabled, &1))

    groups =
      Map.reject(registry.groups, fn {{source, _group}, _value} ->
        MapSet.member?(disabled, source)
      end)

    announced =
      Map.reject(registry.announced, fn {source, _groups} ->
        MapSet.member?(disabled, source)
      end)

    changed? =
      fixed != registry.fixed or sources != registry.sources or
        groups != registry.groups or announced != registry.announced

    registry = %{registry | fixed: fixed, sources: sources, groups: groups, announced: announced}
    if changed?, do: changed(registry), else: registry
  end

  def refresh_fixed(%__MODULE__{} = registry, core) do
    case Helyx.Tool.specs(core, registry.only) do
      {:ok, active_tools} ->
        active_tools =
          Enum.reject(active_tools, fn {_tool, spec} -> spec.name in registry.exclude end)

        concurrent = Helyx.Tool.concurrent(active_tools)

        fixed =
          Map.new(active_tools, fn {tool, spec} ->
            {spec.name, {tool, spec, spec.name in concurrent}}
          end)

        apply_fixed(registry, Map.merge(registry.all_fixed, fixed), fixed)

      {:error, _reason} ->
        disabled = Helyx.Core.disabled_plugins(core)

        fixed =
          Map.reject(registry.all_fixed, fn {_name, {tool, _spec, _concurrent?}} ->
            MapSet.member?(disabled, tool)
          end)

        apply_fixed(registry, registry.all_fixed, fixed)
    end
  end

  defp apply_fixed(registry, all_fixed, fixed) do
    groups = prune_colliding_groups(registry.groups, fixed)
    activated = Enum.reject(registry.activated, &is_map_key(fixed, &1))

    if fixed != registry.fixed or all_fixed != registry.all_fixed or groups != registry.groups or
         activated != registry.activated do
      changed(%{
        registry
        | all_fixed: all_fixed,
          fixed: fixed,
          groups: groups,
          activated: activated
      })
    else
      registry
    end
  end

  defp prune_colliding_groups(groups, fixed) when map_size(fixed) == 0, do: groups

  defp prune_colliding_groups(groups, fixed) do
    Map.new(groups, fn {key, %{entries: entries} = group} ->
      {key, %{group | entries: Enum.reject(entries, &is_map_key(fixed, &1.name))}}
    end)
  end

  defp derive(registry) do
    fixed = for {_name, {_tool, spec, _concurrent?}} <- registry.fixed, do: spec
    activated = MapSet.new(registry.activated)

    entries =
      for {_key, %{entries: entries}} <- registry.groups,
          entry <- entries,
          not is_map_key(registry.fixed, entry.name),
          entry.exposure == :direct or MapSet.member?(activated, entry.name),
          do: spec(entry)

    fixed_tools =
      Map.new(registry.fixed, fn {name, {tool, _spec, concurrent?}} ->
        {name, {tool, concurrent?}}
      end)

    tools =
      for {{source, _group}, %{entries: entries}} <- registry.groups,
          entry <- entries,
          not is_map_key(fixed_tools, entry.name),
          into: fixed_tools,
          do: {entry.name, {source, false}}

    %{registry | specs: Enum.sort_by(fixed ++ entries, & &1.name), tools: tools}
  end

  def announce(%__MODULE__{} = registry, source, groups) do
    if is_map_key(registry.announced, source) or not group_names?(groups) do
      :error
    else
      room = @max_groups - map_size(registry.groups)
      {kept, left} = groups |> Enum.sort() |> Enum.split(room)
      added = Map.new(kept, &{{source, &1}, %{state: :starting, entries: []}})

      registry = %{
        registry
        | groups: Map.merge(registry.groups, added),
          announced: Map.put(registry.announced, source, kept)
      }

      {:ok, changed(registry), left_out(left), {:ok, kept}}
    end
  end

  defp group_names?(groups) do
    is_list(groups) and not List.improper?(groups) and
      Enum.all?(
        groups,
        &(is_binary(&1) and byte_size(&1) in 1..@max_group_bytes and String.valid?(&1))
      ) and
      length(Enum.uniq(groups)) == length(groups)
  end

  defp left_out([]), do: []

  defp left_out(groups) do
    head = "#{length(groups)} tool groups over the cap of #{@max_groups} were left out: "
    room = @max_text_bytes - byte_size(head) + 2
    [cap(head <> Enum.join(fitting(groups, room, []), ", "))]
  end

  defp fitting([name | rest], room, acc) when byte_size(name) + 2 <= room,
    do: fitting(rest, room - byte_size(name) - 2, [name | acc])

  defp fitting(_names, _room, acc), do: Enum.reverse(acc)

  def put(%__MODULE__{} = registry, source, group, value) do
    with true <- group in Map.get(registry.announced, source, []),
         {:ok, registry, notices} <- put_group(registry, {source, group}, value) do
      {:ok, registry, notices, :ok}
    else
      _error -> :error
    end
  end

  defp put_group(registry, key, :starting),
    do: {:ok, set(registry, key, :starting, []), []}

  defp put_group(registry, key, {:error, text}) when is_binary(text),
    do: {:ok, set(registry, key, {:error, cap(text)}, []), []}

  defp put_group(registry, {_source, group} = key, {:ok, entries}) when is_list(entries) do
    if List.improper?(entries) do
      :error
    else
      {kept, rejected} = check(entries, taken(registry, key), [], [])

      if length(kept) + others(registry, key) > @max_entries do
        text = "the session holds at most #{@max_entries} source tools"
        {:ok, set(registry, key, {:error, text}, []), [cap("tool group #{group}: " <> text)]}
      else
        {:ok, set(registry, key, :ready, kept), rejected(group, rejected)}
      end
    end
  end

  defp put_group(_registry, _key, _value), do: :error

  defp set(registry, key, state, entries),
    do:
      changed(%{
        registry
        | groups: Map.put(registry.groups, key, %{state: state, entries: entries})
      })

  # Re-cap activated list after group changes because spec byte sizes may have grown.
  defp changed(registry) do
    registry = %{registry | version: registry.version + 1}
    derive(%{registry | activated: capped(registry, registry.activated)})
  end

  defp others(registry, key),
    do: Enum.sum(for {other, group} <- registry.groups, other != key, do: length(group.entries))

  defp taken(registry, key) do
    entries =
      for {other, group} <- registry.groups, other != key, entry <- group.entries, do: entry.name

    MapSet.new(Map.keys(registry.fixed) ++ entries)
  end

  defp check([], _taken, kept, rejected), do: {Enum.reverse(kept), Enum.reverse(rejected)}

  defp check([entry | rest], taken, kept, rejected) do
    case entry_error(entry, taken) do
      nil ->
        entry = Map.take(entry, [:name, :description, :parameters, :exposure])
        check(rest, MapSet.put(taken, entry.name), [entry | kept], rejected)

      reason ->
        check(rest, taken, kept, [{label(entry), reason} | rejected])
    end
  end

  defp entry_error(
         %{name: name, description: description, parameters: parameters, exposure: exposure},
         taken
       ) do
    cond do
      not Helyx.Tool.name?(name) ->
        "a name outside the tool name rule"

      MapSet.member?(taken, name) ->
        "the name is taken"

      spec = ToolSpecs.spec_error(description, parameters) ->
        spec

      not match?(%{"type" => "object"}, parameters) ->
        "parameters that are not an object schema with \"type\" => \"object\""

      exposure not in [:direct, :deferred] ->
        "an exposure other than direct or deferred"

      true ->
        nil
    end
  end

  defp entry_error(_entry, _taken), do: "not an entry"

  defp label(%{name: name}), do: if(Helyx.Tool.name?(name), do: name, else: "an entry")
  defp label(_entry), do: "an entry"

  defp rejected(_group, []), do: []

  defp rejected(group, rejected) do
    reasons = Enum.map_join(rejected, "; ", fn {label, reason} -> "#{label}: #{reason}" end)
    [cap("tool group #{group}: #{length(rejected)} tools were left out: " <> reasons)]
  end

  def remove(%__MODULE__{} = registry, source) do
    {gone, groups} =
      Map.split_with(registry.groups, fn {{owner, _group}, _} -> owner == source end)

    notices =
      for {{_source, group}, _} <- Enum.sort(gone),
          do: cap("tool group #{group} ended: its tools left the session")

    {changed(%{registry | groups: groups, announced: Map.delete(registry.announced, source)}),
     notices}
  end

  # Reverse batch so highest-ranked names sit at the tail and are evicted last.
  def activate(%__MODULE__{} = registry, names) do
    deferred = Map.new(deferred(registry))
    batch = names |> Enum.uniq() |> Enum.filter(&is_map_key(deferred, &1))
    list = (registry.activated -- batch) ++ Enum.reverse(batch)
    derive(%{registry | activated: capped(registry, list)})
  end

  def restore(%__MODULE__{} = registry, activated), do: derive(%{registry | activated: activated})

  defp capped(registry, list) do
    deferred = Map.new(deferred(registry))
    sizes = Map.new(list, &{&1, spec_bytes(deferred[&1])})
    drop_front(list, length(list), Enum.sum_by(list, &sizes[&1]), sizes)
  end

  defp drop_front([name | rest], count, bytes, sizes)
       when count > @max_activated or bytes > @max_activated_bytes,
       do: drop_front(rest, count - 1, bytes - sizes[name], sizes)

  defp drop_front(list, _count, _bytes, _sizes), do: list

  defp spec_bytes(nil), do: 0

  defp spec_bytes(entry) do
    {:ok, bytes} = Helyx.Message.encoded_size(spec(entry))
    bytes
  end

  defp spec(entry), do: Map.take(entry, [:name, :description, :parameters])

  defp deferred(registry) do
    for {{_source, group}, %{entries: entries}} <- registry.groups,
        %{exposure: :deferred} = entry <- entries,
        do: {entry.name, Map.put(entry, :group, group)}
  end

  def view(%__MODULE__{} = registry, pending) do
    entries = for {_name, entry} <- deferred(registry), do: Map.delete(entry, :exposure)

    groups =
      for {{_source, group}, %{state: state, entries: tools}} <- Enum.sort(registry.groups),
          do: %{group: group, state: state, tools: length(tools)}

    %{
      version: registry.version,
      entries: entries,
      activated: registry.activated,
      groups: groups,
      pending: pending
    }
  end

  def notice(registry, text) when is_binary(text) do
    if String.valid?(text), do: {:ok, registry, [cap(text)], :ok}, else: :error
  end

  def notice(_registry, _text), do: :error

  defp cap(text) do
    text = String.replace_invalid(text)
    text |> binary_part(0, min(@max_text_bytes, byte_size(text))) |> String.replace_invalid("")
  end
end
