defmodule Helyx.Tool.ToolSearch do
  @moduledoc """
  `tool_search`: finds the deferred tools of the session's tool sources, such
  as the tools of MCP servers, and activates the matches, so the next model
  call can call them (`Helyx.Tool.deferred/2`, `Helyx.Tool.activate/1`).

  It ranks the deferred entries of the ready groups by BM25 over the words of
  the name, the description, and the parameter names and descriptions; an
  entry whose name is a word of the query ranks first. With no match while a
  group is starting or a source is pending, it waits for each change and
  ranks again, at most 30,000 ms from its first look. See
  `docs/features/mcp-client.md`.
  """

  @behaviour Helyx.Tool

  alias Helyx.Tool.Args

  @max_query_bytes 1_024
  @max_limit 10
  @default_limit 5
  @max_description_bytes 1_024
  @max_failure_bytes 512
  @wait_ms 30_000
  @k1 1.2
  @b 0.75

  @impl true
  def name, do: "tool_search"

  @impl true
  def description do
    "Search the tools that are not loaded yet, such as the tools of MCP servers, and load the " <>
      "matches: they are callable from the next model call. Give words that describe the " <>
      "task, or tool names. An empty query lists the tool groups with their state."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "query" => %{
          "type" => "string",
          "maxLength" => @max_query_bytes,
          "description" => "Words that describe the tool, or tool names; empty to list the groups"
        },
        "limit" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => @max_limit,
          "default" => @default_limit,
          "description" => "The most tools to load, 1 to #{@max_limit}"
        }
      },
      "required" => ["query"]
    }
  end

  @impl true
  def run(args, _cwd) do
    with {:ok, args} <- Args.check(args, parameters()) do
      if String.trim(args["query"]) == "",
        do: {:ok, groups_text(Helyx.Tool.deferred(nil, 0))},
        else: search(args["query"], args["limit"])
    end
  end

  defp search(query, limit) do
    deadline = System.monotonic_time(:millisecond) + @wait_ms
    look(Helyx.Tool.deferred(nil, 0), parse(query, limit), deadline, %{})
  end

  defp look(view, query, deadline, known) do
    counts = counts(view.entries, query.terms, known)

    case best(counts, query) do
      [] -> wait(view, query, deadline, counts)
      matches -> load(matches)
    end
  end

  defp wait(view, query, deadline, counts) do
    time_left = deadline - System.monotonic_time(:millisecond)

    if starting?(view) and time_left > 0 do
      case Helyx.Tool.deferred(view.version, time_left) do
        %{version: version} = next when version != view.version ->
          look(next, query, deadline, counts)

        same ->
          no_match(same)
      end
    else
      no_match(view)
    end
  end

  defp starting?(view),
    do: view.pending != [] or Enum.any?(view.groups, &(&1.state == :starting))

  defp no_match(view), do: {:ok, lines(["No tool matches the query." | state_lines(view)])}

  # Re-read `deferred` after activation so tools dropped by the cap or emptied groups are reported accurately.
  defp load(matches) do
    Helyx.Tool.activate(Enum.map(matches, & &1.name))
    view = Helyx.Tool.deferred(nil, 0)
    activated = MapSet.new(view.activated)

    descriptions =
      for %{name: name} = entry <- view.entries,
          name in activated,
          into: %{},
          do: {name, entry.description}

    {kept, left_out} = Enum.split_with(matches, &is_map_key(descriptions, &1.name))

    {:ok,
     lines(
       Enum.map(kept, &"#{&1.name}: #{one_line(descriptions[&1.name])}") ++
         joined(
           "Not loaded, by the cap of loaded tools or a change of their group: ",
           Enum.map(left_out, & &1.name)
         ) ++
         state_lines(view) ++ ["The listed tools are callable from the next model call."]
     )}
  end

  defp state_lines(view) do
    starting = for %{group: group, state: :starting} <- view.groups, do: flat(group)

    joined("Groups still starting: ", starting) ++
      pending_line(view) ++
      for(
        %{group: group, state: {:error, text}} <- view.groups,
        do:
          "Group #{flat(group)} failed: #{Helyx.Text.cap(flat(text), @max_failure_bytes, :head)}"
      )
  end

  defp pending_line(view), do: joined("Tool sources still starting: ", view.pending)

  defp joined(_head, []), do: []
  defp joined(head, names), do: [head <> Enum.join(names, ", ") <> "."]

  defp groups_text(%{groups: [], pending: []}), do: "No tool groups."

  defp groups_text(view), do: lines(Enum.map(view.groups, &group_line/1) ++ pending_line(view))

  defp group_line(%{group: group, state: state, tools: tools}),
    do: "#{flat(group)}: #{state_text(state, tools)}"

  defp state_text(:ready, 1), do: "ready, 1 tool"
  defp state_text(:ready, tools), do: "ready, #{tools} tools"
  defp state_text(:starting, _tools), do: "starting"

  defp state_text({:error, text}, _tools),
    do: "failed: #{Helyx.Text.cap(flat(text), @max_failure_bytes, :head)}"

  defp lines(lines), do: Enum.join(lines, "\n")

  defp one_line(text), do: text |> flat() |> Helyx.Text.cap(@max_description_bytes, :head)

  defp flat(text), do: String.replace(text, ~r/\R+/u, " ")

  @doc false
  @spec rank([map()], String.t(), pos_integer()) :: [map()]
  def rank(entries, query, limit) do
    query = parse(query, limit)
    entries |> counts(query.terms, %{}) |> best(query)
  end

  defp parse(query, limit),
    do: %{names: Enum.uniq(String.split(query)), terms: MapSet.new(words(query)), limit: limit}

  defp counts(entries, terms, known) do
    Map.new(entries, fn entry ->
      {entry, Map.get_lazy(known, entry, fn -> count(entry, terms) end)}
    end)
  end

  defp count(entry, terms) do
    words = words(entry.name) ++ words(entry.description) ++ schema_words(entry.parameters)
    {words |> Enum.filter(&MapSet.member?(terms, &1)) |> Enum.frequencies(), length(words)}
  end

  defp best(counts, query) do
    by_name = Map.new(counts, fn {entry, _counts} -> {entry.name, entry} end)
    exact = for name <- query.names, is_map_key(by_name, name), do: by_name[name]
    named = MapSet.new(query.names)

    ranked =
      counts
      |> scores()
      |> Enum.reject(fn {entry, _score} -> MapSet.member?(named, entry.name) end)
      |> Enum.sort_by(fn {entry, score} -> {-score, entry.name} end)
      |> Enum.map(&elem(&1, 0))

    Enum.take(exact ++ ranked, query.limit)
  end

  defp scores(counts) do
    total = map_size(counts)
    lengths = Enum.sum_by(counts, fn {_entry, {_freq, length}} -> length end)
    average = max(lengths, 1) / max(total, 1)

    with_term =
      counts
      |> Enum.flat_map(fn {_entry, {freq, _length}} -> Map.keys(freq) end)
      |> Enum.frequencies()

    for {entry, {freq, length}} <- counts, map_size(freq) > 0 do
      norm = @k1 * (1 - @b + @b * length / average)

      score =
        Enum.sum_by(freq, fn {term, f} ->
          n = with_term[term]
          :math.log(1 + (total - n + 0.5) / (n + 0.5)) * f * (@k1 + 1) / (f + norm)
        end)

      {entry, score}
    end
  end

  defp words(text) do
    text
    |> String.split(~r/[^\p{L}\p{N}]+|(?<=\p{Ll})(?=\p{Lu})/u, trim: true)
    |> Enum.map(&String.downcase/1)
  end

  defp schema_words(%{} = schema) do
    Enum.flat_map(schema, fn
      {"properties", %{} = properties} ->
        Enum.flat_map(properties, fn {name, value} -> words(name) ++ schema_words(value) end)

      {"description", text} when is_binary(text) ->
        words(text)

      {_key, value} ->
        schema_words(value)
    end)
  end

  defp schema_words(list) when is_list(list), do: Enum.flat_map(list, &schema_words/1)
  defp schema_words(_value), do: []
end
