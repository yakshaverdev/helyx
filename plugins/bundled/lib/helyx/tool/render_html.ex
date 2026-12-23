defmodule Helyx.Tool.RenderHTML do
  @moduledoc """
  Shows a chart, a diagram, or an interactive mockup inline in the chat as
  an `html` UI block (`Helyx.UIBlocks.html/3`, `docs/features/ui-blocks.md`).

  The HTML comes inline in `html` or from an `.html` file at `path`; exactly
  one of the two. The content is at most `max_html_bytes/0` bytes, and the
  block within the bound of a UI block once encoded, or the call fails. A client shows the HTML in a
  sandbox with scripts and an opaque origin, with no access to the app.
  """

  @behaviour Helyx.Tool

  alias Helyx.Tool.Args

  @max_html_bytes 48_000
  @extensions ~w(.html .htm)

  @doc "The most bytes of the HTML of one block."
  @spec max_html_bytes() :: pos_integer()
  def max_html_bytes, do: @max_html_bytes

  @impl true
  def name, do: "render_html"

  @impl true
  def description do
    "Render a self-contained HTML visual (a chart, a diagram, or an interactive mockup) " <>
      "inline in the chat. Give the HTML in html, or the path of an .html file; exactly one. " <>
      "Inline every script and style; the frame has no network access to the app. " <>
      "The page can use the CSS variables --stage, --shell, --float, --ink, --dim, --line, " <>
      "--you, and --agent to match the theme. At most #{@max_html_bytes} bytes."
  end

  @impl true
  def concurrent?, do: true

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "title" => %{
          "type" => "string",
          "minLength" => 1,
          "maxLength" => 200,
          "description" => "A short title, shown above the visual"
        },
        "html" => %{
          "type" => "string",
          "minLength" => 1,
          "maxLength" => @max_html_bytes,
          "description" => "The HTML document, with inline scripts and styles"
        },
        "path" => %{
          "type" => "string",
          "minLength" => 1,
          "description" => "Path of an .html file, absolute or relative to the working directory"
        },
        "height" => %{
          "type" => "integer",
          "minimum" => 120,
          "maximum" => 1200,
          "default" => 360,
          "description" => "Height of the frame in pixels"
        }
      },
      "required" => ["title"]
    }
  end

  @impl true
  def run(args, cwd) do
    with {:ok, args} <- Args.check(args, parameters()),
         {:ok, html} <- content(args["html"], args["path"], cwd),
         {:ok, block} <- block(args["title"], html, args["height"]) do
      {:ok, "Rendered HTML visual: #{args["title"]}", [block]}
    end
  end

  # Escapes in the JSON encode can push a block of max_html_bytes() raw bytes
  # over the bound; refuse it rather than show only the title.
  defp block(title, html, height) do
    case Helyx.UIBlock.check(Helyx.UIBlocks.html(title, html, height: height)) do
      {:ok, %{"cut" => true}} ->
        {:error, "the HTML is over the bound of a UI block once encoded; make it smaller"}

      {:ok, block} ->
        {:ok, block}
    end
  end

  defp content(html, nil, _cwd) when is_binary(html), do: {:ok, html}

  defp content(nil, path, nil) when is_binary(path),
    do: {:error, "no working directory is set for this session"}

  defp content(nil, path, cwd) when is_binary(path), do: read(path, Path.expand(path, cwd))
  defp content(nil, nil, _cwd), do: {:error, "give one of html or path"}
  defp content(_html, _path, _cwd), do: {:error, "give one of html or path, not both"}

  defp read(path, full) do
    with :ok <- extension(path, full),
         {:ok, %File.Stat{type: :regular, size: size}} <- File.stat(full),
         :ok <- fits(path, size),
         {:ok, html} <- File.read(full),
         :ok <- utf8(path, html) do
      {:ok, html}
    else
      {:ok, %File.Stat{}} ->
        {:error, "#{path} is not a regular file"}

      {:error, reason} when is_atom(reason) ->
        {:error, "cannot read #{path}: #{:file.format_error(reason)}"}

      {:error, _message} = error ->
        error
    end
  end

  defp extension(path, full) do
    if String.downcase(Path.extname(full)) in @extensions,
      do: :ok,
      else: {:error, "#{path} must be an .html file"}
  end

  defp fits(_path, size) when size <= @max_html_bytes, do: :ok

  defp fits(path, size),
    do: {:error, "#{path} has #{size} bytes; the most is #{@max_html_bytes}"}

  defp utf8(path, html) do
    if String.valid?(html), do: :ok, else: {:error, "#{path} is not valid UTF-8"}
  end
end
