defmodule Helyx.Provider.OpenRouter do
  @moduledoc """
  The OpenRouter endpoint of `Helyx.Provider.OpenAI`: `openrouter/<model>`,
  where the model is an OpenRouter id such as `anthropic/claude-sonnet-4.5`,
  with the key in `OPENROUTER_API_KEY`.
  """
  use Helyx.Provider.OpenAI,
    id: "openrouter",
    base_url: "https://openrouter.ai/api/v1",
    key_env: "OPENROUTER_API_KEY",
    catalog: "openrouter"
end
