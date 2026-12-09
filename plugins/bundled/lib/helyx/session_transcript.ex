defmodule Helyx.SessionTranscript do
  @moduledoc false
  # The saved transcript of a session as Markdown, for a prompt of
  # `Helyx.UtilityModel`. It reads `Helyx.Store` only, so a running turn goes
  # on and the transcript stays as it is. Shared by `Helyx.Aside` and
  # `Helyx.Handoff`.

  # The newest part of the transcript that goes to the model.
  @max_bytes 96 * 1024
  @max_text_bytes 64 * 1024

  @doc "The most bytes of a question or a goal that goes with the transcript."
  def max_text_bytes, do: @max_text_bytes

  @spec read(Helyx.Core.name(), String.t()) ::
          {:ok, model :: String.t(), markdown :: String.t()} | {:error, :not_found | term()}
  def read(core, session_id) do
    store = Helyx.Core.store(core)

    with dir when dir != nil <- Helyx.Core.config(core, :sessions_dir),
         {:ok, meta} <- Helyx.Store.find(store, session_id),
         {:ok, markdown} <- Helyx.Store.export_markdown(store, session_id) do
      {:ok, meta.model, Helyx.Text.cap(markdown, @max_bytes, :tail)}
    else
      nil -> {:error, :not_found}
      {:error, :invalid_id} -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  @doc "Runs one utility model call on the transcript of `session_id`, trimmed."
  @spec complete(Helyx.Core.name(), String.t(), keyword(), (String.t() -> keyword())) ::
          {:ok, String.t()} | {:error, term()}
  def complete(core, session_id, opts, prompt) do
    with {:ok, model, transcript} <- read(core, session_id),
         {:ok, text} <-
           Helyx.UtilityModel.complete(
             core,
             opts[:model] || model,
             prompt.(transcript) ++ Keyword.take(opts, [:timeout_ms])
           ) do
      {:ok, String.trim(text)}
    end
  end
end
