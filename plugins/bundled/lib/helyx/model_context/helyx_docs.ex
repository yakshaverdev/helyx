defmodule Helyx.ModelContext.HelyxDocs do
  @moduledoc false

  # The docs are those of the Helyx checkout that holds this file. In a Hex
  # package this file is in `deps/helyx_plugins` of a product, and the same
  # number of folders up is the product, whose README is not the Helyx one:
  # then there is no root, and no docs section.
  @checkout Path.expand("../../../../..", __DIR__)
  @docs_root if Path.join(@checkout, "plugins/bundled/lib/helyx/model_context") == __DIR__,
               do: @checkout
  @docs_rule "You run in Helyx. Read these files only when the user asks about Helyx itself: " <>
               "its architecture, wire protocol, pairing, Hub, hooks, or skills. Use your normal tools to read them."
  @docs_map [
    {"architecture and plugins", ["README.md", "docs/architecture.md"]},
    {"wire protocol and clients", ["docs/wire-protocol.md", "docs/pairing.md"]},
    {"hub and schedules", ["docs/hub.md"]},
    {"hooks and safety", ["docs/hooks.md"]},
    {"skills", ["docs/skills.md"]}
  ]

  @spec opts(keyword()) :: keyword()
  def opts(opts \\ []) do
    [
      docs_root: opts[:docs_root] || @docs_root,
      docs_heading: "Helyx docs",
      docs_root_label: "Helyx root",
      docs_rule: @docs_rule,
      docs_map: @docs_map
    ]
  end
end
