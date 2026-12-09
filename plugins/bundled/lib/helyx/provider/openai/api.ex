defmodule Helyx.Provider.OpenAI.API do
  @moduledoc """
  The OpenAI API endpoint of `Helyx.Provider.OpenAI`: `openai/<model>`, with
  the key in `OPENAI_API_KEY`.
  """
  use Helyx.Provider.OpenAI,
    id: "openai",
    base_url: "https://api.openai.com/v1",
    key_env: "OPENAI_API_KEY",
    catalog: "openai"
end
