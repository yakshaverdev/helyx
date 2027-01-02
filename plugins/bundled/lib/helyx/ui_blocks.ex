defmodule Helyx.UIBlocks do
  @moduledoc """
  Constructors for the UI blocks of the kinds `plan`, `diagram`, `media`,
  `html`, and `secret`. Each returns a flat block with its
  fallback `text`; an optional field that is `nil` is left out. Core checks
  the block where it enters (`Helyx.UIBlock.check/1`) and cuts one over the
  bound.
  """

  @type block :: Helyx.UIBlock.t()

  @doc """
  A `plan` block. `opts`: `:body`, the markdown plan (default `""`);
  `:status`, `"draft"`, `"approved"`, or `"rejected"` (default `"draft"`);
  `:steps`, a list of `%{"title" => title, "status" => status}`. `text` is the
  markdown plan.
  """
  @spec plan(String.t(), keyword()) :: block()
  def plan(title, opts \\ []) when is_binary(title) do
    body = Keyword.get(opts, :body, "")
    status = Keyword.get(opts, :status, "draft")
    steps = Keyword.get(opts, :steps)

    compact(%{
      "kind" => "plan",
      "text" => plan_text(title, status, body, steps),
      "title" => title,
      "status" => status,
      "body" => body,
      "steps" => steps
    })
  end

  defp plan_text(title, status, body, steps) do
    step_lines = Enum.map(steps || [], &"- [#{&1["status"]}] #{&1["title"]}")

    ["# #{title} (#{status})", blank(body) | [Enum.join(step_lines, "\n")]]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  defp blank(nil), do: ""
  defp blank(text), do: text

  @doc """
  A `diagram` block of `format` `"mermaid"`, `"svg"`, or `"dot"`. `opts`:
  `:title`. `text` is a fenced code block of `source`.
  """
  @spec diagram(String.t(), String.t(), keyword()) :: block()
  def diagram(format, source, opts \\ [])
      when format in ["mermaid", "svg", "dot"] and is_binary(source) do
    compact(%{
      "kind" => "diagram",
      "text" => "```#{format}\n#{source}\n```",
      "format" => format,
      "source" => source,
      "title" => opts[:title]
    })
  end

  @doc """
  A `media` block of the MIME type `mime`. `opts`: `:path`, `:url`, `:alt`,
  `:width`, and `:height`. `text` is `[media: <alt or mime>] <path or url>`.
  """
  @spec media(String.t(), keyword()) :: block()
  def media(mime, opts \\ []) when is_binary(mime) do
    where = opts[:path] || opts[:url]
    text = String.trim_trailing("[media: #{opts[:alt] || mime}] #{where}")

    compact(%{
      "kind" => "media",
      "text" => text,
      "mime" => mime,
      "path" => opts[:path],
      "url" => opts[:url],
      "alt" => opts[:alt],
      "width" => opts[:width],
      "height" => opts[:height]
    })
  end

  @min_height 120
  @max_height 1200
  @default_height 360

  @doc """
  An `html` block: a self-contained HTML document that a client shows in a
  sandbox with scripts and no same origin. `opts`: `:height`, the frame
  height in pixels, clamped to #{@min_height}..#{@max_height} (default
  #{@default_height}). `text` is `[html: <title>]`. A block over the bound of
  `Helyx.UIBlock.check/1` is cut to its text, so a client shows the title.
  """
  @spec html(String.t(), String.t(), keyword()) :: block()
  def html(title, html, opts \\ []) when is_binary(title) and is_binary(html) do
    %{
      "kind" => "html",
      "text" => "[html: #{title}]",
      "title" => title,
      "html" => html,
      "height" => clamp_height(Keyword.get(opts, :height))
    }
  end

  defp clamp_height(height) when is_integer(height),
    do: height |> max(@min_height) |> min(@max_height)

  defp clamp_height(_height), do: @default_height

  @doc """
  A `secret` block, the request of an ask. `opts`: `:hint`, and `:delivery`,
  `"file"`, `"env"`, or `"inline"` (default `"file"`). `text` is
  `secret: <label>`; it never holds a value.
  """
  @spec secret(String.t(), keyword()) :: block()
  def secret(label, opts \\ []) when is_binary(label) do
    delivery = opts[:delivery] || "file"

    compact(%{
      "kind" => "secret",
      "text" => "secret: #{label}",
      "label" => label,
      "hint" => opts[:hint],
      "delivery" => delivery
    })
  end

  @max_trace_rows 50

  @doc """
  A `code_trace` block summarizing nested tool calls made during one `codemode`
  run. Groups repeated calls by tool name and caps rows at #{@max_trace_rows}.
  """
  @spec code_trace(non_neg_integer(), [map()]) :: block()
  def code_trace(duration_ms, calls) when is_integer(duration_ms) and is_list(calls) do
    total = length(calls)
    failed = Enum.count(calls, &(&1.status != :ok))
    grouped = group_trace_calls(calls) |> Enum.take(@max_trace_rows)

    summary =
      case {total, failed} do
        {0, _} -> "0 calls in #{duration_ms} ms"
        {1, 0} -> "1 call in #{duration_ms} ms"
        {n, 0} -> "#{n} calls in #{duration_ms} ms"
        {1, 1} -> "1 call (1 failed) in #{duration_ms} ms"
        {n, f} -> "#{n} calls (#{f} failed) in #{duration_ms} ms"
      end

    %{
      "kind" => "code_trace",
      "text" => summary,
      "duration_ms" => duration_ms,
      "total" => total,
      "failed" => failed,
      "calls" => grouped
    }
  end

  defp group_trace_calls(calls) do
    {order, stats} =
      Enum.reduce(calls, {[], %{}}, fn %{name: name, status: status, ms: ms}, {order, acc} ->
        case Map.fetch(acc, name) do
          {:ok, row} ->
            row = %{
              row
              | "count" => row["count"] + 1,
                "ok" => row["ok"] + if(status == :ok, do: 1, else: 0),
                "error" => row["error"] + if(status == :ok, do: 0, else: 1),
                "ms" => row["ms"] + ms
            }

            {order, Map.put(acc, name, row)}

          :error ->
            row = %{
              "name" => name,
              "count" => 1,
              "ok" => if(status == :ok, do: 1, else: 0),
              "error" => if(status == :ok, do: 0, else: 1),
              "ms" => ms
            }

            {[name | order], Map.put(acc, name, row)}
        end
      end)

    order |> Enum.reverse() |> Enum.map(&Map.fetch!(stats, &1))
  end

  defp compact(block), do: Map.reject(block, fn {_key, value} -> is_nil(value) end)
end
