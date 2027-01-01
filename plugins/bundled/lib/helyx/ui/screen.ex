defmodule Helyx.UI.Screen do
  @moduledoc """
  Behaviour for declarative cross-platform screens served by `Helyx.UI.Extension`.

  A screen declares static metadata via `meta/0`, renders a declarative
  `Helyx.UI` tree via `render/2`, and optionally handles mutations via
  `handle_action/3`.
  """

  @type screen_meta :: %{
          required(:id) => String.t(),
          required(:title) => String.t(),
          optional(:icon) => String.t(),
          optional(:badge) => String.t() | integer() | nil,
          optional(:hidden) => boolean(),
          optional(:topics) => [String.t()],
          optional(:default) => boolean()
        }

  @type action_outcome ::
          :ok
          | {:ok, map()}
          | {:invalid, map()}
          | {:invalid, String.t(), map()}
          | {:conflict, String.t() | map()}
          | {:error, String.t()}

  @doc "Returns screen metadata (`:id`, `:title`, optional `:icon`, `:badge`, `:hidden`, `:topics`, `:default`)."
  @callback meta() :: screen_meta()

  @doc "Renders a validated `Helyx.UI.screen/3` tree for the given string-keyed `params` and server `ctx`."
  @callback render(params :: map(), ctx :: map()) :: map()

  @doc "Handles a declarative `action` dispatched via `ui.action`."
  @callback handle_action(action :: String.t(), params :: map(), ctx :: map()) :: action_outcome()

  @optional_callbacks handle_action: 3
end
