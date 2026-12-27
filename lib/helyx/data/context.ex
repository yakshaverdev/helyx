defmodule Helyx.Context do
  @moduledoc """
  What a provider sees on one call: a system prompt, the conversation messages,
  and the tool specs available to run. Every provider passes `system` and
  `tools` to the model within its protocol limits (`Helyx.Provider`).
  """

  defstruct system: nil, messages: [], tools: []

  @type t :: %__MODULE__{
          system: String.t() | nil,
          messages: [Helyx.Message.t()],
          tools: [Helyx.Tool.spec()]
        }
end
