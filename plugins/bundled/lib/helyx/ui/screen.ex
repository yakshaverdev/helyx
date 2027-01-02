defmodule Helyx.UI.Screen do
  @moduledoc """
  Behaviour for cross-platform screens served by `Helyx.UI.Extension`.

  A screen declares static metadata via `meta/0`.

  - **Declarative screens** (default, `renderer: :declarative`) render a
    validated `Helyx.UI` tree via `render/2` and optionally handle mutations via
    `handle_action/3`.
  - **Web Surface screens** (`renderer: :web`) declare an explicit `ops` and
    `topics` allowlist (and optional `entry` under `clients/web/` and `chrome`
    hint) and are compiled into self-contained ESM bundles by
    `Helyx.ProductSupervisor.UiBuilder` to run inside isolated WebViews on
    Desktop and Mobile. Web Surface screens do not need `render/2`.
  """

  @type screen_meta :: %{
          required(:id) => String.t(),
          required(:title) => String.t(),
          optional(:icon) => String.t(),
          optional(:badge) => String.t() | integer() | nil,
          optional(:hidden) => boolean(),
          optional(:topics) => [String.t()],
          optional(:default) => boolean(),
          optional(:renderer) => :declarative | :web | String.t(),
          optional(:entry) => String.t(),
          optional(:ops) => [String.t()],
          optional(:chrome) => :default | :minimal | :none | String.t()
        }

  @type action_outcome ::
          :ok
          | {:ok, map()}
          | {:invalid, map()}
          | {:invalid, String.t(), map()}
          | {:conflict, String.t() | map()}
          | {:error, String.t()}

  @doc "Returns screen metadata (`:id`, `:title`, optional `:icon`, `:badge`, `:hidden`, `:topics`, `:default`, `:renderer`, `:entry`, `:ops`, `:chrome`)."
  @callback meta() :: screen_meta()

  @doc "Renders a validated `Helyx.UI.screen/3` tree for declarative screens."
  @callback render(params :: map(), ctx :: map()) :: map()

  @doc "Handles a declarative `action` dispatched via `ui.action`."
  @callback handle_action(action :: String.t(), params :: map(), ctx :: map()) :: action_outcome()

  @optional_callbacks render: 2, handle_action: 3
end
