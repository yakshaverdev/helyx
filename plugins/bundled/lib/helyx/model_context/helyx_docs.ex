defmodule Helyx.ModelContext.HelyxDocs do
  @moduledoc false

  # The docs are those of the Helyx checkout that holds this file. In a Hex
  # package this file is in `deps/helyx_plugins` of a product, and the same
  # number of folders up is the product, whose README is not the Helyx one:
  # then there is no root, and no docs section.
  @checkout Path.expand("../../../../..", __DIR__)
  @docs_root if Path.join(@checkout, "plugins/bundled/lib/helyx/model_context") == __DIR__,
               do: @checkout
  @docs_rule "You run in Helyx. Read these files only when the user asks about Helyx itself: its plugins, " <>
               "tools, providers, TUI, sessions, or compaction. Use your normal tools to read them."
  @docs_map [
    {"architecture and plugins",
     [
       "README.md",
       "docs/adr/0016-simplification-reset.md",
       "docs/adr/0005-one-project-for-bundled-plugins.md"
     ]},
    {"providers",
     [
       "docs/adr/0002-two-provider-kinds.md",
       "docs/features/one-provider-path.md",
       "docs/features/openai-compatible.md"
     ]},
    {"tools",
     [
       "docs/features/coding-agent.md",
       "docs/adr/0003-hands-process.md"
     ]},
    {"TUI and clients",
     [
       "docs/adr/0006-client-contract.md",
       "docs/features/wire-protocol.md",
       "docs/features/tui-session-switch.md"
     ]},
    {"sessions and hub",
     [
       "docs/features/session-lifecycle.md",
       "docs/features/session-list.md",
       "docs/features/hub.md",
       "docs/adr/0001-transcript-shape-and-session-file.md"
     ]},
    {"compaction", ["docs/features/harness-compaction.md"]},
    {"context files and this prompt",
     ["docs/features/context-files.md", "docs/features/agent-self-knowledge.md"]},
    {"skills", ["docs/features/skills.md"]}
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
