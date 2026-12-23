defmodule Helyx.Hub.Params do
  @moduledoc false

  alias Helyx.Hub.Schedules

  @max_cwd_bytes 4_096
  @max_model_bytes 256
  @max_title_bytes 256
  @max_labels 16
  @max_label_bytes 64
  @max_project_name_bytes 128
  @max_project_icon_bytes Helyx.Transport.WebSocket.Bounds.get("project_icon_bytes")
  @max_query_bytes 256
  @max_limit 256
  @default_limit 50
  @max_text_bytes 16_384
  @max_ahead_s 31_622_400
  @max_hook_label_bytes 64
  @placeholder "{{payload}}"
  @every_s 300..2_678_400
  @rule_keys [:timezone, :local_time, :weekdays]
  @max_record_prompt_bytes 1_024
  # SQLite signed 64-bit integer bound.
  @max_cursor_time 2 ** 63 - 1
  @plain_actions %{
    "pin" => :pin,
    "unpin" => :unpin,
    "unsnooze" => :unsnooze,
    "settle" => :settle,
    "reopen" => :reopen,
    "archive" => :archive
  }
  @organize_actions ["snooze", "mark_read" | Map.keys(@plain_actions)]

  @ops %{
    "hub.records.get" => %{
      params: [{"session", :session, :id, :required}],
      across: nil,
      answer: {:only, :session}
    },
    "hub.records.delete" => %{
      params: [{"session", :session, :id, :required}],
      across: nil,
      answer: {:only, :session}
    },
    "hub.records.update" => %{
      params: [
        {"session", :session, :id, :required},
        {"title", :title, {:text, 0, @max_title_bytes}, :optional},
        {"labels", :labels, :labels, :optional},
        {"visibility", :visibility, :visibility, :optional},
        {"project", :project_id, :project, :optional},
        {"archived", :archived, :boolean, :optional}
      ],
      across: :one_change,
      answer: {:changes, :session}
    },
    "session.organize" => %{
      params: [
        {"session", :session, :id, :required},
        {"action", :action, :organize_action, :required},
        {"snoozed_until", :snoozed_until, :at, :optional},
        {"seq", :seq, :seq, :optional}
      ],
      across: :organize,
      answer: :organize
    },
    "hub.records.search" => %{
      params: [
        {"query", :query, {:bytes, @max_query_bytes}, :optional},
        {"labels", :labels, :labels, :optional},
        {"project", :project_id, :project, :optional},
        {"archived", :archived, :boolean, :optional},
        {"mine", :mine, :boolean, :optional},
        {"limit", :limit, :limit, {:default, @default_limit}},
        {"after", :after, :after, :optional}
      ],
      across: nil,
      answer: :filters
    },
    "hub.projects.create" => %{
      params: [
        {"name", :name, {:text, 1, @max_project_name_bytes}, :required},
        {"icon", :icon, :icon, :optional}
      ],
      across: nil,
      answer: :filters
    },
    "hub.projects.update" => %{
      params: [
        {"project", :project_id, :id, :required},
        {"name", :name, {:text, 1, @max_project_name_bytes}, :optional},
        {"icon", :icon, :icon, :optional}
      ],
      across: :one_change,
      answer: {:changes, :project_id}
    },
    "hub.projects.delete" => %{
      params: [{"project", :project_id, :id, :required}],
      across: nil,
      answer: {:only, :project_id}
    },
    "hub.schedules.create" => %{
      params: [
        {"session", :session, :id, :required},
        {"at", :at, :at, :optional},
        {"every", :every, {:range, @every_s}, :optional},
        {"prompt", :prompt, {:long_text, 1, @max_text_bytes}, :required},
        {"timezone", :timezone, :timezone, :optional},
        {"local_time", :local_time, :local_time, :optional},
        {"weekdays", :weekdays, :weekdays, :optional}
      ],
      across: :schedule,
      answer: :schedule
    },
    "hub.schedules.list" => %{
      params: [{"session", :session, :id, :optional}],
      across: nil,
      answer: {:or_nil, :session}
    },
    "hub.schedules.delete" => %{
      params: [{"schedule", :schedule, :id, :required}],
      across: nil,
      answer: {:only, :schedule}
    },
    "hub.subscriptions.create" => %{
      params: [
        {"session", :session, :id, :required},
        {"prompt", :template, {:long_text, 1, @max_text_bytes}, :required},
        {"label", :label, {:text, 0, @max_hook_label_bytes}, {:default, ""}}
      ],
      across: :placeholder,
      answer: {:nested, :session, [:template, :label]}
    },
    "hub.subscriptions.list" => %{
      params: [{"session", :session, :id, :optional}],
      across: nil,
      answer: {:or_nil, :session}
    },
    "hub.subscriptions.delete" => %{
      params: [{"subscription", :subscription, :id, :required}],
      across: nil,
      answer: {:only, :subscription}
    }
  }

  def ops, do: Map.keys(@ops)

  @doc false
  def schedule_bounds,
    do: %{max_ahead_s: @max_ahead_s, every_s: @every_s, max_prompt_bytes: @max_text_bytes}

  def check(op, params) when is_map(params) do
    case Map.fetch(@ops, op) do
      {:ok, row} -> run(row, params)
      :error -> :bad_params
    end
  end

  def check(_op, _params), do: :bad_params

  def max_cwd_bytes, do: @max_cwd_bytes

  def max_model_bytes, do: @max_model_bytes

  @doc false
  def record_fields?(cwd, model) do
    (is_nil(cwd) or
       (is_binary(cwd) and byte_size(cwd) in 1..@max_cwd_bytes//1 and String.valid?(cwd))) and
      text?(model, 1, @max_model_bytes)
  end

  def max_text_bytes, do: @max_text_bytes

  def max_limit, do: @max_limit

  def default_limit, do: @default_limit

  # Defer `:text_too_large` until all other params and cross-field rules pass.
  defp run(row, params) do
    with :ok <- keys(params, row.params),
         {:ok, checked, large} <- values(params, row.params),
         :ok <- across(row.across, checked) do
      if large, do: :text_too_large, else: answer(row.answer, checked)
    end
  end

  defp keys(params, specs) do
    named = Enum.map(specs, &elem(&1, 0))

    if Enum.all?(Map.keys(params), &(&1 in named)), do: :ok, else: :bad_params
  end

  defp values(params, specs) do
    Enum.reduce_while(specs, {:ok, %{}, nil}, fn {key, field, type, presence},
                                                 {:ok, acc, large} ->
      case checked(type, fetch(params, key, presence)) do
        {:large, value} -> {:cont, {:ok, Map.put(acc, field, value), :text_too_large}}
        {:ok, checked} -> {:cont, {:ok, Map.put(acc, field, checked), large}}
        :absent -> {:cont, {:ok, acc, large}}
        :bad_params -> {:halt, :bad_params}
      end
    end)
  end

  defp checked(type, {:ok, value}) do
    with :large <- value(type, value), do: {:large, value}
  end

  defp checked(_type, missing), do: missing

  defp fetch(params, key, :required) do
    case Map.fetch(params, key) do
      {:ok, value} -> {:ok, value}
      :error -> :bad_params
    end
  end

  defp fetch(params, key, :optional) do
    case Map.fetch(params, key) do
      {:ok, value} -> {:ok, value}
      :error -> :absent
    end
  end

  defp fetch(params, key, {:default, default}) do
    case Map.fetch(params, key) do
      {:ok, value} -> {:ok, value}
      :error -> {:ok, default}
    end
  end

  defp across(nil, _checked), do: :ok
  defp across(:one_change, checked) when map_size(checked) > 1, do: :ok
  defp across(:one_change, _checked), do: :bad_params

  # `snoozed_until` goes with `snooze` only, and is required there; `seq` with `mark_read` only.
  defp across(:organize, %{action: "snooze"} = checked) do
    if Map.has_key?(checked, :snoozed_until) and not Map.has_key?(checked, :seq),
      do: :ok,
      else: :bad_params
  end

  defp across(:organize, %{action: action} = checked) do
    if Map.has_key?(checked, :snoozed_until) or
         (action != "mark_read" and Map.has_key?(checked, :seq)),
       do: :bad_params,
       else: :ok
  end

  # A plain schedule needs `at`. A local wall-clock rule needs its zone and time, takes no
  # `every`, and treats `at`, when given, as the earliest run.
  defp across(:schedule, checked) do
    case Map.take(checked, @rule_keys) do
      rule when map_size(rule) == 0 ->
        if Map.has_key?(checked, :at), do: :ok, else: :bad_params

      %{timezone: _, local_time: _} ->
        if Map.has_key?(checked, :every), do: :bad_params, else: :ok

      _partial ->
        :bad_params
    end
  end

  defp across(:placeholder, %{template: template}) do
    if length(String.split(template, @placeholder)) == 2, do: :ok, else: :bad_params
  end

  defp answer({:only, field}, checked), do: {:ok, Map.fetch!(checked, field)}

  defp answer({:tuple, fields}, checked),
    do: {:ok, fields |> Enum.map(&Map.fetch!(checked, &1)) |> List.to_tuple()}

  defp answer({:changes, field}, checked),
    do: {:ok, {Map.fetch!(checked, field), Map.delete(checked, field)}}

  defp answer(:filters, checked), do: {:ok, checked}

  defp answer({:nested, field, fields}, checked),
    do: {:ok, {Map.fetch!(checked, field), Map.new(fields, &{&1, Map.get(checked, &1)})}}

  defp answer({:or_nil, field}, checked), do: {:ok, Map.get(checked, field)}

  defp answer(:schedule, checked) do
    fields = Map.new([:at, :every, :prompt | @rule_keys], &{&1, Map.get(checked, &1)})
    {:ok, {Map.fetch!(checked, :session), first_run(fields)}}
  end

  defp answer(:organize, %{session: session, action: "snooze", snoozed_until: at}),
    do: {:ok, {session, {:snooze, at}}}

  defp answer(:organize, %{session: session, action: "mark_read"} = checked),
    do: {:ok, {session, {:mark_read, Map.get(checked, :seq)}}}

  defp answer(:organize, %{session: session, action: action}),
    do: {:ok, {session, Map.fetch!(@plain_actions, action)}}

  defp value(:id, value) when is_binary(value), do: {:ok, value}

  defp value(:visibility, value) when value in ["private", "hub"], do: {:ok, value}

  defp value(:project, nil), do: {:ok, nil}
  defp value(:project, value) when is_binary(value), do: {:ok, value}

  defp value(:boolean, value) when is_boolean(value), do: {:ok, value}

  # A null icon clears it.
  defp value(:icon, nil), do: {:ok, nil}
  defp value(:icon, value), do: value({:text, 1, @max_project_icon_bytes}, value)

  defp value(:organize_action, value) when value in @organize_actions, do: {:ok, value}

  defp value(:seq, value) when is_integer(value) and value in 0..@max_cursor_time//1,
    do: {:ok, value}

  defp value(:limit, value) when is_integer(value) and value in 1..@max_limit, do: {:ok, value}

  defp value(:after, value) when is_binary(value), do: cursor(value)

  defp value(:at, value) when is_integer(value), do: at(value)

  defp value(:labels, value), do: labels(value)

  defp value(:timezone, value) do
    if Schedules.timezone?(value), do: {:ok, value}, else: :bad_params
  end

  defp value(:local_time, value) when is_binary(value) do
    if value =~ ~r/\A([01][0-9]|2[0-3]):[0-5][0-9]\z/, do: {:ok, value}, else: :bad_params
  end

  defp value(:weekdays, [_ | _] = days) do
    if Enum.all?(days, &(is_integer(&1) and &1 in 1..7)),
      do: {:ok, days |> Enum.uniq() |> Enum.sort()},
      else: :bad_params
  end

  defp value({:range, range}, value) when is_integer(value) do
    if value in range, do: {:ok, value}, else: :bad_params
  end

  defp value({:bytes, max}, value) when is_binary(value) and byte_size(value) <= max,
    do: {:ok, value}

  defp value({:text, min, max}, value) do
    if text?(value, min, max), do: {:ok, value}, else: :bad_params
  end

  defp value({:long_text, min, max}, value) when is_binary(value) do
    cond do
      not String.valid?(value) or byte_size(value) < min -> :bad_params
      byte_size(value) > max -> :large
      true -> {:ok, value}
    end
  end

  defp value(_type, _value), do: :bad_params

  # The first run of a local rule: at `at` or after it, else after now.
  defp first_run(%{timezone: nil} = fields), do: fields

  defp first_run(fields) do
    from = if fields.at, do: fields.at - 1, else: System.os_time(:second)
    %{fields | at: Schedules.next_local_run(from, Schedules.rule(fields), Schedules.tz_db())}
  end

  defp cursor(cursor) do
    case Regex.run(~r/\A(0|[1-9][0-9]{0,18}):([A-Za-z0-9_-]{12})\z/, cursor) do
      [_, time, id] -> bounded(String.to_integer(time), id)
      nil -> :bad_params
    end
  end

  defp bounded(at, id) when at <= @max_cursor_time, do: {:ok, {at, id}}
  defp bounded(_at, _id), do: :bad_params

  defp at(at) do
    now = System.os_time(:second)

    if at >= now and at <= now + @max_ahead_s, do: {:ok, at}, else: :bad_params
  end

  defp labels(labels) when is_list(labels) do
    set = Enum.uniq(labels)

    if length(set) <= @max_labels and Enum.all?(set, &text?(&1, 1, @max_label_bytes)),
      do: {:ok, set},
      else: :bad_params
  end

  defp labels(_labels), do: :bad_params

  # Cut on a UTF-8 boundary in the caller so Hub calls never carry full prompts.
  def cut(text) do
    head = binary_part(text, 0, min(byte_size(text), @max_record_prompt_bytes))
    Enum.find([head | trims(head)], &String.valid?/1)
  end

  defp trims(head) do
    for n <- 1..3, byte_size(head) > n, do: binary_part(head, 0, byte_size(head) - n)
  end

  def text?(text, min, max) do
    is_binary(text) and byte_size(text) in min..max//1 and String.valid?(text) and
      not String.match?(text, ~r/[\x{0}-\x{1f}\x{7f}-\x{9f}]/u)
  end
end
