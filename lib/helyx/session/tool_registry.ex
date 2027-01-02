defmodule Helyx.Session.ToolRegistry do
  @moduledoc false
  # Pure registry of fixed tools and dynamic source tool groups for one session.

  alias Helyx.Session.{Input, ToolSpecs}

  defstruct fixed: %{},
            only: nil,
            exclude: [],
            groups: %{},
            announced: %{},
            sources: [],
            activated: [],
            activated_order: [],
            version: 0,
            fixed_version: 0,
            waiters: %{},
            specs: [],
            tools: %{}

  @type t :: %__MODULE__{
          fixed: %{String.t() => {module(), Helyx.Tool.spec(), boolean()}},
          only: [String.t()] | nil,
          exclude: [String.t()],
          groups: %{{module(), String.t()} => %{state: term(), entries: [map()]}},
          announced: %{module() => [String.t()]},
          sources: [module()],
          activated: [String.t()],
          activated_order: [String.t()],
          version: non_neg_integer(),
          fixed_version: non_neg_integer(),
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

    derive(%__MODULE__{fixed: fixed, only: only, exclude: exclude, sources: sources})
  end

  def refresh_fixed(%__MODULE__{} = registry, tools, concurrent) do
    fixed =
      Map.new(tools, fn {tool, spec} -> {spec.name, {tool, spec, spec.name in concurrent}} end)

    next = derive(%{registry | fixed: fixed})

    if next.specs == registry.specs and next.tools == registry.tools,
      do: next,
      else: changed(%{next | fixed_version: registry.fixed_version + 1})
  end

  def modules(%__MODULE__{} = registry),
    do: Map.new(registry.tools, fn {name, {tool, _concurrent?}} -> {name, tool} end)

  @doc false
  @spec sources_pending?(t(), %{pid() => module()}) :: boolean()
  def sources_pending?(%__MODULE__{announced: announced, groups: groups}, sources)
      when is_map(sources) do
    Enum.any?(sources, fn {_pid, plugin} -> source_pending?(plugin, announced, groups) end)
  end

  defp source_pending?(plugin, announced, groups) do
    case Map.fetch(announced, plugin) do
      :error -> true
      {:ok, group_names} -> Enum.any?(group_names, &group_pending?(groups, plugin, &1))
    end
  end

  defp group_pending?(groups, plugin, group) do
    case Map.fetch(groups, {plugin, group}) do
      :error -> true
      {:ok, %{state: :starting}} -> true
      {:ok, _ready_or_error} -> false
    end
  end

  defp derive(registry) do
    fixed =
      for({_name, {_tool, spec, _concurrent?}} <- registry.fixed, do: spec)
      |> Enum.sort_by(& &1.name)

    source_entries =
      for {_key, %{entries: entries}} <- registry.groups,
          entry <- entries,
          not is_map_key(registry.fixed, entry.name),
          do: entry

    direct =
      for(%{exposure: :direct} = entry <- source_entries, do: spec(entry))
      |> Enum.sort_by(& &1.name)

    deferred_by_name =
      for %{exposure: :deferred} = entry <- source_entries, into: %{}, do: {entry.name, entry}

    activated =
      for name <- registry.activated_order,
          entry = Map.get(deferred_by_name, name),
          entry != nil,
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

    # Keep fixed and direct specs in a stable prefix; append dynamically activated tools at the tail.
    %{registry | specs: fixed ++ direct ++ activated, tools: tools}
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
    is_list(groups) and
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
    {kept, rejected} = check(entries, taken(registry, key), [], [])

    if length(kept) + others(registry, key) > @max_entries do
      text = "the session holds at most #{@max_entries} source tools"
      {:ok, set(registry, key, {:error, text}, []), [cap("tool group #{group}: " <> text)]}
    else
      {:ok, set(registry, key, :ready, kept), rejected(group, rejected)}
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
    next_activated = capped(registry, registry.activated)
    next_order = sync_order(registry.activated_order, next_activated)
    derive(%{registry | activated: next_activated, activated_order: next_order})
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
        base =
          entry
          |> Map.take([:name, :description, :parameters, :exposure])
          |> maybe_put_output_schema(Map.get(entry, :output_schema))

        check(rest, MapSet.put(taken, base.name), [base | kept], rejected)

      reason ->
        check(rest, taken, kept, [{label(entry), reason} | rejected])
    end
  end

  defp maybe_put_output_schema(base, %{} = schema) do
    if Input.json_object(schema, 16_384) == :ok,
      do: Map.put(base, :output_schema, schema),
      else: base
  end

  defp maybe_put_output_schema(base, _other), do: base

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
  # Keep wire presentation order (`activated_order`) separate from LRU eviction
  # order (`activated`) so re-activating an already-loaded tool never reorders specs.
  def activate(%__MODULE__{} = registry, names) do
    deferred = Map.new(deferred(registry))
    batch = names |> Enum.uniq() |> Enum.filter(&is_map_key(deferred, &1))
    list = (registry.activated -- batch) ++ Enum.reverse(batch)
    next_activated = capped(registry, list)
    next_order = sync_order(registry.activated_order, next_activated)
    derive(%{registry | activated: next_activated, activated_order: next_order})
  end

  def restore(%__MODULE__{} = registry, activated, activated_order \\ nil) do
    order = activated_order || activated
    derive(%{registry | activated: activated, activated_order: order})
  end

  @doc false
  def sync_order(prev_order, next_activated) do
    kept_set = MapSet.new(next_activated)
    retained = Enum.filter(prev_order, &MapSet.member?(kept_set, &1))
    retained_set = MapSet.new(retained)
    added = Enum.reject(next_activated, &MapSet.member?(retained_set, &1))
    retained ++ added
  end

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

  def catalog(%__MODULE__{} = registry, pending) do
    fixed =
      for {_name, {tool, spec, concurrent?}} <- registry.fixed do
        %{
          name: spec.name,
          description: spec.description,
          parameters: spec.parameters,
          output_schema: ToolSpecs.output_schema(tool),
          group: nil,
          source: nil,
          concurrent?: concurrent?
        }
      end

    sourced =
      for {{source, group}, %{entries: entries}} <- registry.groups,
          entry <- entries,
          not is_map_key(registry.fixed, entry.name) do
        %{
          name: entry.name,
          description: entry.description,
          parameters: entry.parameters,
          output_schema: Map.get(entry, :output_schema),
          group: group,
          source: source,
          concurrent?: false
        }
      end

    groups =
      for {{_source, group}, %{state: state, entries: tools}} <- Enum.sort(registry.groups),
          do: %{group: group, state: state, tools: length(tools)}

    %{
      version: registry.version,
      entries: Enum.sort_by(fixed ++ sourced, & &1.name),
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
