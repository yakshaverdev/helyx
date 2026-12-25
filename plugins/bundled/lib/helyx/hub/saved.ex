defmodule Helyx.Hub.Saved do
  @moduledoc false

  alias Helyx.Hub
  alias Helyx.Hub.Params

  # 15s wire deadline minus 500ms reply margin.
  @run_ms 15_000 - 500

  def page(arg, auth, params) do
    until = System.monotonic_time(:millisecond) + @run_ms

    case params(params) do
      {:ok, cwd, cursor, limit} ->
        case Hub.call(arg.hub, {:saved, auth, cwd, cursor, limit}, until) do
          {:ok, rows} -> {:ok, page(rows, limit)}
          other -> other
        end

      early ->
        after_credential(arg, auth, early)
    end
  end

  defp after_credential(arg, auth, early) do
    case Hub.call(arg.hub, {:credential, auth}) do
      :ok -> early
      other -> other
    end
  end

  defp params(params) do
    with true <- Enum.all?(Map.keys(params), &(&1 in ~w(cwd after limit))),
         {:ok, cwd} <- optional(params, "cwd", &is_binary/1),
         {:ok, limit} <-
           optional(params, "limit", &(is_integer(&1) and &1 in 1..Params.max_limit())),
         {:ok, cursor} <- optional(params, "after", &is_binary/1),
         {:ok, cursor} <- cursor(cursor),
         :ok <- cwd(cwd) do
      {:ok, cwd, cursor, limit || Params.default_limit()}
    else
      {:error, :invalid_cwd} = error -> error
      _ -> {:error, :bad_params}
    end
  end

  defp optional(params, key, valid?) do
    case Map.fetch(params, key) do
      :error -> {:ok, nil}
      {:ok, value} -> if valid?.(value), do: {:ok, value}, else: :error
    end
  end

  defp cwd(nil), do: :ok

  defp cwd(cwd) do
    if String.valid?(cwd) and not String.contains?(cwd, <<0>>),
      do: :ok,
      else: {:error, :invalid_cwd}
  end

  defp cursor(nil), do: {:ok, nil}

  defp cursor(cursor) do
    with [time, id] <- String.split(cursor, ":", parts: 2),
         {time, ""} <- Integer.parse(time),
         true <- id =~ ~r/\A[A-Za-z0-9_-]{12}\z/ do
      {:ok, {time, id}}
    else
      _ -> :error
    end
  end

  defp page(rows, limit) do
    {page, rest} = Enum.split(rows, limit)
    next = if rest != [], do: next(List.last(page))
    %{"items" => Enum.map(page, &item/1), "next" => next}
  end

  defp item(row),
    do: %{
      "id" => row.session_id,
      "cwd" => row.cwd,
      "model" => row.model,
      "mtime" => row.active_at,
      "prompt" => row.prompt
    }

  defp next(row), do: "#{row.active_at}:#{row.session_id}"

  def newest(arg, auth, cwd) do
    case cwd(cwd) do
      :ok -> Hub.call(arg.hub, {:newest, auth, cwd})
      early -> after_credential(arg, auth, early)
    end
  end
end
