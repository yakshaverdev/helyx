defmodule Helyx.Reason do
  @moduledoc """
  Formats unexpected error/exit terms into bounded user-facing text and concise log lines.
  """

  require Logger

  @max_text_bytes 4000
  @text_opts [binaries: :as_strings, limit: 50, printable_limit: @max_text_bytes]
  @log_opts [limit: 50, printable_limit: 160]

  defguardp is_frame(frame)
            when (tuple_size(frame) == 4 and is_atom(elem(frame, 0)) and
                    is_atom(elem(frame, 1)) and
                    (is_integer(elem(frame, 2)) or is_list(elem(frame, 2))) and
                    is_list(elem(frame, 3))) or
                   (tuple_size(frame) == 3 and is_function(elem(frame, 0)) and
                      is_list(elem(frame, 1)) and is_list(elem(frame, 2)))

  defguardp is_stacktrace(list) when is_list(list) and is_tuple(hd(list)) and is_frame(hd(list))

  @doc "Returns bounded valid UTF-8 text describing `reason` without raw stacktraces."
  @spec text(term()) :: String.t()
  def text(reason) do
    text = describe(reason)
    text |> binary_part(0, min(@max_text_bytes, byte_size(text))) |> String.replace_invalid("")
  end

  @doc "Logs `label` and the kind of `reason` as a warning."
  @spec log(String.t(), term()) :: :ok
  def log(label, reason), do: Logger.warning(fn -> label <> ": " <> kind(reason) end)

  @doc "Logs `label` and a bounded inspection of `reason` as a warning."
  @spec log_term(String.t(), term()) :: :ok
  def log_term(label, reason) do
    Logger.warning(fn -> label <> ": " <> inspect(reason, @log_opts) end)
  end

  @doc "Runs `fun` in a spawned task, logging unexpected crashes before re-raising."
  @spec task(String.t(), (-> result)) :: result when result: term()
  def task(label, fun) do
    fun.()
  catch
    :exit, reason
    when reason in [:normal, :shutdown] or
           (is_tuple(reason) and tuple_size(reason) == 2 and elem(reason, 0) == :shutdown) ->
      :erlang.raise(:exit, reason, __STACKTRACE__)

    class, reason ->
      kind = if class == :throw, do: ":nocatch", else: kind(reason)
      Logger.error(fn -> label <> ": " <> kind end)
      :erlang.raise(class, reason, __STACKTRACE__)
  end

  defp kind(%module{}) when is_atom(module), do: inspect(module)
  defp kind(atom) when is_atom(atom), do: inspect(atom)
  defp kind(tuple) when tuple_size(tuple) > 0, do: kind(elem(tuple, 0))
  defp kind(_term), do: "term"

  defp describe(text) when is_binary(text), do: text
  defp describe(:not_saved), do: "new messages of this session are not saved"

  defp describe(reason) do
    case crash(reason) do
      {:ok, error} -> error_message(error)
      :error -> inspect(reason, @text_opts)
    end
  end

  defp crash({error, stack}) when is_stacktrace(stack), do: {:ok, error}
  defp crash(%_{__exception__: true} = exception), do: {:ok, exception}
  defp crash({tag, reason}) when is_atom(tag), do: crash(reason)
  defp crash({:provider_error, kind, reason}) when is_atom(kind), do: crash(reason)

  defp crash({reason, {module, fun, args}})
       when is_atom(module) and is_atom(fun) and is_list(args),
       do: crash(reason)

  defp crash(_reason), do: :error

  defp error_message(error) do
    case Exception.normalize(:error, error, []) do
      %_{__exception__: true} = exception -> Exception.message(exception)
      other -> inspect(other, @text_opts)
    end
  end
end
