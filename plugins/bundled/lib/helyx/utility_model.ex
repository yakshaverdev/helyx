defmodule Helyx.UtilityModel do
  @moduledoc """
  One model call outside a session, for a short utility prompt such as a
  title or a summary: a system prompt and one user message in, the text of
  the answer out, with no tools, no transcript, and no events.

      {:ok, title} =
        Helyx.UtilityModel.complete(core, "openrouter/openai/gpt-5-mini",
          system: "Give a title of at most six words.",
          prompt: transcript_text
        )

  The model ref names a provider plugin of `core` that implements
  `Helyx.Provider.Loop` (an OpenAI-compatible endpoint, or the fake
  provider); a harness provider runs a whole program per session, so it
  gives `{:error, {:unsupported_provider, id}}`. The call runs in a Task of
  the Core and is killed at `timeout_ms`.
  """

  alias Helyx.{Message, ModelRef}

  @default_timeout_ms 30_000

  @doc """
  Runs one model call and returns its text. `opts`: `:prompt` (required),
  `:system`, and `:timeout_ms` (default #{@default_timeout_ms}).

  Errors: `{:invalid_model_ref, ref}`, `{:unknown_provider, id}`,
  `{:unsupported_provider, id}`, `:timeout`, and the error of the provider.
  """
  @spec complete(Helyx.Core.name(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def complete(core, model_ref, opts) do
    prompt = Keyword.fetch!(opts, :prompt)
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    with {:ok, ref} <- ModelRef.parse(model_ref),
         {:ok, provider} <- Helyx.Provider.find(core, ref.provider),
         true <-
           Helyx.Provider.Loop.loop?(provider) || {:error, {:unsupported_provider, ref.provider}} do
      context = %Helyx.Context{
        system: system_blocks(opts[:system]),
        messages: [Message.user(prompt)]
      }

      stream_opts = [
        core: core,
        provider_id: ref.provider,
        session_id: Helyx.Session.Id.new(),
        turn_id: "utility",
        cwd: File.cwd!(),
        max_output_tokens: nil,
        prompt_cache: :none
      ]

      task =
        Task.Supervisor.async_nolink(Helyx.Core.task_supervisor(core), fn ->
          call(provider, ref.model, context, stream_opts)
        end)

      case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        {:exit, reason} -> {:error, {:exit, reason}}
        nil -> {:error, :timeout}
      end
    end
  end

  defp system_blocks(nil), do: []
  defp system_blocks(""), do: []
  defp system_blocks(text) when is_binary(text), do: [text]

  defp system_blocks(list) when is_list(list) do
    if Enum.all?(list, &is_binary/1) do
      Enum.reject(list, &(&1 == ""))
    else
      raise ArgumentError, ":system list entries must be strings"
    end
  end

  defp system_blocks(other),
    do:
      raise(
        ArgumentError,
        ":system must be a string, list of strings, or nil, got: #{inspect(other)}"
      )

  # A stream that ends with no `:done` or `:error` fails, as in `Helyx.Provider.Loop`.
  defp call(provider, model, context, opts) do
    with {:ok, events} <- provider.stream(model, context, opts) do
      case Enum.reduce_while(events, {:text, []}, &event/2) do
        {:text, _partial} -> {:error, :stream_ended}
        result -> result
      end
    end
  end

  defp event({:text_delta, text}, {:text, acc}), do: {:cont, {:text, [acc | text]}}
  defp event({:done, _info}, {:text, acc}), do: {:halt, {:ok, IO.iodata_to_binary(acc)}}
  defp event({:error, reason}, _acc), do: {:halt, {:error, reason}}
  defp event(_thinking_or_tool_call, acc), do: {:cont, acc}
end
