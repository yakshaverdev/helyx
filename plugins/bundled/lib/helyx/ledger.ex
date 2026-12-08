defmodule Helyx.Ledger do
  @moduledoc """
  The usage ledger of a sessions folder: folds stored session entries over a
  window into totals, days, models, projects, sessions, replies, tools, hooks,
  denies, compactions, and skips. Reads `<sessions_dir>/helyx.db` directly via
  `Helyx.Store` in read-only WAL mode.
  """

  import Bitwise

  alias Helyx.{Message, Store}
  alias Helyx.Session.{HookEntry, Totals}
  alias Helyx.Store.Codec

  @max_files 10_000
  @max_bucket 40

  defstruct since: nil,
            until: nil,
            files: 0,
            skipped_files: 0,
            skipped_entries: 0,
            too_large: 0,
            torn: 0,
            totals: %Totals{},
            by_day: %{},
            by_model: %{},
            by_project: %{},
            sessions: %{},
            replies: %{},
            tools: %{},
            hooks: %{},
            denies: %{},
            compactions: 0

  @typedoc "One session of the ledger, keyed by its session id."
  @type session :: %{
          cwd: String.t(),
          prompt: String.t() | nil,
          totals: Totals.t(),
          parent: String.t() | nil
        }

  @typedoc "The tool calls and the histogram of the wall times of one tool."
  @type tool :: %{
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          buckets: %{non_neg_integer() => non_neg_integer()},
          max: non_neg_integer() | nil
        }

  @type t :: %__MODULE__{
          since: DateTime.t() | nil,
          until: DateTime.t() | nil,
          files: non_neg_integer(),
          skipped_files: non_neg_integer(),
          skipped_entries: non_neg_integer(),
          too_large: non_neg_integer(),
          torn: non_neg_integer(),
          totals: Totals.t(),
          by_day: %{String.t() => Totals.t()},
          by_model: %{String.t() => Totals.t()},
          by_project: %{String.t() => Totals.t()},
          sessions: %{String.t() => session()},
          replies: %{String.t() => %{String.t() => non_neg_integer()}},
          tools: %{String.t() => tool()},
          hooks: %{{String.t(), String.t()} => non_neg_integer()},
          denies: %{String.t() => non_neg_integer()},
          compactions: non_neg_integer()
        }

  @doc """
  Reads the sessions store under `dir` and folds the entries of the window
  from `:since` up to `:until` into a ledger.

  `:since` and `:until` are UTC `DateTime`s with `since < until`; any other
  value is `{:error, :invalid_window}`. `:cwd` is an absolute folder path that
  keeps one project after `Path.expand/1` of it and of each session `cwd`; a
  relative path is `{:error, :invalid_cwd}` and an absent one reads every
  folder. `:max_files` lowers the session count limit for a test.
  """
  @spec read(Path.t(), keyword()) :: {:ok, t()} | {:error, :invalid_window | :invalid_cwd}
  def read(dir, opts) do
    with {:ok, since, until} <- window(opts),
         {:ok, cwd} <- cwd(opts) do
      max_files = opts |> Keyword.get(:max_files, @max_files) |> max(0)
      {:ok, fold_store(dir, since, until, cwd, max_files)}
    end
  end

  @doc false
  @spec percentile(tool(), float()) :: non_neg_integer() | nil
  def percentile(%{buckets: buckets, max: max}, p) do
    total = buckets |> Map.values() |> Enum.sum()

    if total == 0, do: nil, else: edge(buckets, max, ceil(p * total), 0, 0)
  end

  defp edge(_buckets, _max, _target, k, _running) when k > @max_bucket, do: nil

  defp edge(buckets, max, target, k, running) do
    running = running + Map.get(buckets, k, 0)

    cond do
      running < target -> edge(buckets, max, target, k + 1, running)
      k == @max_bucket -> max
      true -> 1 <<< k
    end
  end

  defp window(opts) do
    since = opts[:since]
    until = opts[:until]

    if match?(%DateTime{}, since) and match?(%DateTime{}, until) and
         DateTime.compare(since, until) == :lt do
      {:ok, since, until}
    else
      {:error, :invalid_window}
    end
  end

  defp cwd(opts) do
    case Keyword.fetch(opts, :cwd) do
      :error ->
        {:ok, nil}

      {:ok, nil} ->
        {:ok, nil}

      {:ok, path} when is_binary(path) ->
        if Path.type(path) == :absolute,
          do: {:ok, Path.expand(path)},
          else: {:error, :invalid_cwd}

      {:ok, _other} ->
        {:error, :invalid_cwd}
    end
  end

  defp fold_store(dir, since, until, cwd, max_files) do
    empty = %__MODULE__{since: since, until: until}

    case Store.with_db(dir, &fold_db(&1, empty, since, cwd, max_files)) do
      {:ok, ledger} -> ledger
      {:error, :not_found} -> empty
      {:error, _reason} -> %{empty | skipped_files: 1}
    end
  end

  defp fold_db(db, ledger, since, cwd, max_files) do
    since_unix = DateTime.to_unix(since)

    case Store.list_sessions(db, since: since_unix, include_children: true) do
      {:ok, sessions} ->
        matched = Enum.filter(sessions, &match_cwd?(cwd, &1.cwd))
        {kept, over} = Enum.split(matched, max_files)
        ledger = %{ledger | skipped_files: ledger.skipped_files + length(over)}
        Enum.reduce(kept, ledger, &fold_session(db, &1, &2))

      {:error, _reason} ->
        %{ledger | skipped_files: ledger.skipped_files + 1}
    end
  end

  defp fold_session(db, meta, ledger) do
    case Store.list_entries(db, session_id: meta.id) do
      {:ok, entries} ->
        parent_id = meta.parent && meta.parent.session_id
        session = %{cwd: meta.cwd, prompt: nil, totals: %Totals{}, parent: parent_id}

        ledger = %{
          ledger
          | files: ledger.files + 1,
            sessions: Map.put(ledger.sessions, meta.id, session)
        }

        acc = %{ledger: ledger, session_id: meta.id, cwd: meta.cwd, calls: %{}}
        Enum.reduce(entries, acc, &fold_row/2).ledger

      {:error, _reason} ->
        %{ledger | skipped_files: ledger.skipped_files + 1}
    end
  end

  defp fold_row(%{type: type, timestamp: ts, payload: payload}, acc) do
    case parse_timestamp(ts) do
      {:ok, dt} -> fold_entry(type, payload, dt, acc)
      :error -> bump(acc, :skipped_entries)
    end
  end

  defp match_cwd?(nil, _cwd), do: true

  defp match_cwd?(cwd, session_cwd) when is_binary(session_cwd),
    do: Path.expand(session_cwd) == cwd

  defp parse_timestamp(ts) when is_binary(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _offset} -> {:ok, dt}
      {:error, _reason} -> :error
    end
  end

  defp parse_timestamp(_ts), do: :error

  defp bump(acc, field), do: %{acc | ledger: Map.update!(acc.ledger, field, &(&1 + 1))}

  defp in_window?(dt, %{since: since, until: until}) do
    DateTime.compare(dt, since) != :lt and DateTime.compare(dt, until) == :lt
  end

  defp fold_entry("message", entry, dt, acc) do
    case decode(entry) do
      :skip -> bump(acc, :skipped_entries)
      %Message{} = message -> fold_message(message, dt, acc)
    end
  end

  defp fold_entry("hook", entry, dt, acc) do
    if HookEntry.valid?(entry) do
      if in_window?(dt, acc.ledger), do: add_hook(acc, entry) |> add_deny(entry), else: acc
    else
      bump(acc, :skipped_entries)
    end
  end

  defp fold_entry("compaction", _entry, dt, acc) do
    if in_window?(dt, acc.ledger), do: bump(acc, :compactions), else: acc
  end

  defp fold_entry(_type, _entry, _dt, acc), do: acc

  defp decode(entry) do
    Codec.decode(entry)
  rescue
    _ -> :skip
  end

  # The prompt is the session's first user message, whether it is inside the
  # window or not: it names the session in the report.
  defp fold_message(%Message{role: :user, origin: %{kind: :user}} = message, _dt, acc),
    do: add_prompt(acc, message)

  # A text of a product, a background run, or a hook is not the user's prompt.
  defp fold_message(%Message{role: :user}, _dt, acc), do: acc

  defp fold_message(%Message{role: :assistant} = message, dt, acc) do
    acc = add_calls(acc, message, dt)
    if in_window?(dt, acc.ledger), do: add_assistant(acc, message, dt), else: acc
  end

  defp fold_message(%Message{role: :tool_result} = message, dt, acc) do
    if in_window?(dt, acc.ledger), do: add_tool_result(acc, message, dt), else: acc
  end

  defp add_prompt(acc, message) do
    case acc.ledger.sessions[acc.session_id] do
      %{prompt: nil} ->
        prompt = message |> Message.text() |> String.slice(0, 60)
        put_in(acc.ledger.sessions[acc.session_id].prompt, prompt)

      _session ->
        acc
    end
  end

  # A call outside the window still joins `calls`, so a result inside the
  # window finds it.
  defp add_calls(acc, %Message{content: content}, dt) do
    ts = DateTime.to_unix(dt, :millisecond)

    calls =
      Enum.reduce(content, acc.calls, fn
        %Message.ToolCall{id: id, name: name}, calls -> Map.put(calls, id, {name, ts})
        _block, calls -> calls
      end)

    %{acc | calls: calls}
  end

  defp add_assistant(acc, message, dt) do
    model = message.model || "unknown"
    project = acc.cwd
    id = acc.session_id

    ledger = %{acc.ledger | totals: Totals.add(acc.ledger.totals, message)}
    ledger = add_count(ledger, :by_day, day(dt), message)
    ledger = add_count(ledger, :by_model, model, message)
    ledger = add_count(ledger, :by_project, project, message)
    ledger = update_session(ledger, id, message)
    ledger = add_reply(ledger, model, message.stop_reason)

    %{acc | ledger: ledger}
  end

  defp add_count(ledger, field, key, message) do
    Map.update!(ledger, field, fn counts ->
      Map.update(counts, key, Totals.add(%Totals{}, message), &Totals.add(&1, message))
    end)
  end

  defp update_session(ledger, id, message) do
    Map.update!(ledger, :sessions, fn sessions ->
      Map.update!(sessions, id, fn session ->
        %{session | totals: Totals.add(session.totals, message)}
      end)
    end)
  end

  defp add_reply(ledger, model, stop_reason) do
    reason = if stop_reason == nil, do: "none", else: Atom.to_string(stop_reason)

    Map.update!(ledger, :replies, fn replies ->
      Map.update(replies, model, %{reason => 1}, fn counts ->
        Map.update(counts, reason, 1, &(&1 + 1))
      end)
    end)
  end

  defp add_hook(acc, %{"point" => point, "answer" => answer}) do
    %{
      acc
      | ledger:
          Map.update!(acc.ledger, :hooks, fn hooks ->
            Map.update(hooks, {point, answer}, 1, &(&1 + 1))
          end)
    }
  end

  defp add_deny(acc, %{"answer" => "deny", "tool" => tool}) when is_binary(tool) do
    %{
      acc
      | ledger:
          Map.update!(acc.ledger, :denies, fn denies ->
            Map.update(denies, tool, 1, &(&1 + 1))
          end)
    }
  end

  defp add_deny(acc, _entry), do: acc

  defp add_tool_result(acc, message, dt) do
    name = message.tool_name || "unknown"
    wall = wall_ms(acc, message, dt)

    %{acc | ledger: Map.update!(acc.ledger, :tools, &add_tool(&1, name, message.is_error, wall))}
  end

  defp add_tool(tools, name, is_error, wall) do
    Map.update(tools, name, new_tool(is_error, wall), &bump_tool(&1, is_error, wall))
  end

  defp new_tool(is_error, wall) do
    %{calls: 1, errors: error_count(is_error), buckets: %{}, max: nil}
    |> add_wall(wall)
  end

  defp bump_tool(tool, is_error, wall) do
    %{tool | calls: tool.calls + 1, errors: tool.errors + error_count(is_error)}
    |> add_wall(wall)
  end

  defp error_count(true), do: 1
  defp error_count(false), do: 0

  # A negative wall time is a clock step, not a duration.
  defp wall_ms(acc, %Message{tool_call_id: id}, dt) do
    case Map.fetch(acc.calls, id) do
      {:ok, {_name, call_ms}} ->
        ms = DateTime.to_unix(dt, :millisecond) - call_ms
        if ms >= 0, do: ms

      :error ->
        nil
    end
  end

  defp add_wall(tool, nil), do: tool

  defp add_wall(tool, ms) do
    k = bucket(ms)

    tool
    |> Map.update!(:buckets, &Map.update(&1, k, 1, fn n -> n + 1 end))
    |> Map.update!(:max, fn
      nil -> ms
      max -> max(max, ms)
    end)
  end

  # Bucket k holds 2^(k - 1) <= v < 2^k ms, and bucket 0 holds 0. The
  # histogram has a fixed size for any number of calls.
  defp bucket(0), do: 0
  defp bucket(ms), do: min(bit_length(ms, 0), @max_bucket)

  defp bit_length(0, n), do: n
  defp bit_length(v, n), do: bit_length(v >>> 1, n + 1)

  defp day(dt), do: dt |> DateTime.to_date() |> Date.to_iso8601()
end
