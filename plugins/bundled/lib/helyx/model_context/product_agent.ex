defmodule Helyx.ModelContext.ProductAgent do
  @moduledoc """
  The model context of the default product agent (ADR 0015, §1, §7, §8): a
  product section, then the Helyx docs, session, skills, and context files
  assembled by `Helyx.ModelContext.Default`.

  The product section names the product, its root, its platforms, and its
  picked plugins, from the manifest `.helyx/product.json`
  (`Helyx.ProductAgent.read_manifest/1`). It states the rule of the bare
  and full layers, how each kind of change reaches the running product, and
  a short guide to the Quiet Board contributions of the desktop and mobile
  shells (`DESIGN.md`, "The six regions").

  The product root is `opts[:product_root]` (set by
  `Helyx.ProductAgent.mode/1`), else the nearest folder at or above the
  working directory that holds a manifest, else the working directory. A
  missing or bad manifest gives a section that says so; the build never
  fails for it. Each build reads the manifest again.
  """

  @behaviour Helyx.ModelContext

  @max_value_bytes 4_096

  @intro """
  You are the default agent of a Helyx product. You change this product for its developer, who \
  talks to you from the product's own apps. Commit each change that works.\
  """

  @layers """
  ### Bare layer and full layer

  - The full layer is the product repo: `mix.exs`, `lib/`, `test/`, `config/`, `ui/`, and \
  `clients/` when it exists. Edit only these files.
  - The bare layer is Helyx itself: Core, the transport, Hub, the bundled plugins, this agent, \
  the client core, and the app shell. It is a versioned dependency (`:helyx`, \
  `:helyx_plugins`), never source in the repo. Never edit `deps/`, `_build/`, or a Helyx \
  checkout.
  - To customize behavior, write a normal plugin in this product repo so safe mode keeps \
  covering it while the bare layer stays clean and upgradeable.
  - Product processes run under the product supervisor, apart from the bare Core, so a crash \
  in product code never stops this chat.\
  """

  @changes """
  ### How a change reaches the product

  - Server (Elixir in `lib/`): run `mix test`, then call the `product` tool \
  (`action: "reload"`, `path: ...`) to compile and reload the source file in place, or \
  `action: "restart_full"` after fixing a safe-mode failure.
  - Mobile JS UI (`ui/mobile/`): bundle it and publish it to `Helyx.MobileBundle`; the phone \
  takes it over the wire. No Mac is needed.
  - Native or Rust (Tauri, Swift, Kotlin, the Rust client kit, native modules): this needs a \
  build on a Mac build node. If no Mac is connected, say so and stop; there is no queue.\
  """

  @guide """
  ### Quiet Board contribution guide

  A shell is product-neutral. A product fills named regions with contributions, data first. A \
  region with no contribution draws nothing.

  - Desktop (Tauri v2, `ui/desktop/product.ts`, a `Product` of `shell/regions.ts`): \
  `stageView` (a Stage view: `id`, `title`, `icon`, `count`, one component that owns the \
  stage; it draws no sidebar, titlebar, or composer), `threadFacets` (a second row line only \
  when a value differs from its group default), `contextStrip` (`pick`, `toggle`, or `mode` \
  under the composer), `inspector` (a summary row and a schema or component detail), \
  `settings` (one group with the product name: rows of title, sentence, control), and \
  `commands` (`id`, `title`, `shortcut`, `when`, `run`).
  - Mobile (Expo React Native, `ui/mobile/product.ts`, a `Product` of \
  `shell/contributions.ts`): `grouping` of the thread list, `rowFacet`, `inspector` (a pill \
  and a sheet), `turnFacts`, `ContextStrip`, `start`, `blockViews`, and `Settings`.
  - Rules: a neutral ground with no hue. Marigold is the user's move (an open ask, focus). \
  Ultramarine is the agent's move (a running turn, a record the agent writes now). No backdrop \
  blur: a floating surface is opaque with a 1 px border. Tabular figures for numbers. One-line \
  rows. Motion only shows a change of state, in 120 to 180 ms.\
  """

  @impl true
  def build(context, opts) do
    cwd = if dir = opts[:cwd], do: Path.expand(dir)
    root = opts[:product_root] || (cwd && Helyx.ProductAgent.find_root(cwd)) || cwd
    runtime_status = runtime_status_section(opts)

    product =
      [@intro, product_section(root), runtime_status, @layers, @changes, @guide]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n\n")

    default_opts =
      opts
      |> Keyword.merge(Helyx.ModelContext.HelyxDocs.opts(opts))
      |> Keyword.put(:base_prompt, product)

    built = Helyx.ModelContext.Default.build(context, default_opts)
    %{built | messages: prepend_runtime_status(built.messages, runtime_status)}
  end

  @impl true
  def user_text(text, opts), do: Helyx.ModelContext.Default.user_text(text, opts)

  defp product_section(nil), do: nil

  defp product_section(root) do
    facts =
      case Helyx.ProductAgent.read_manifest(root) do
        {:ok, manifest} ->
          [
            line("Product", manifest.name),
            line("Repo root", root),
            line("Platforms", list(manifest.platforms)),
            line("Plugins", list(manifest.plugins)),
            line("Bare layer", "Helyx " <> (manifest.helyx_version || "unknown version"))
          ]

        {:error, text} ->
          [
            line("Repo root", root),
            line("Manifest", "not usable: " <> text),
            "Treat the repo root as the product repo, and ask the developer before you guess."
          ]
      end

    Enum.join(["## This product" | facts], "\n")
  end

  @status_timeout_ms 200

  defp runtime_status_section(opts) do
    with sup when not is_nil(sup) <- supervisor(opts),
         %{mode: :safe, last_error: last_error} <- fetch_status(sup) do
      if last_error in [nil, "manual"] do
        Enum.join(
          [
            "## Runtime status",
            "Mode: safe (entered manually; product plugins and children are stopped; bare server and chat remain active)",
            "Do not call `restart_full` unless the developer asks to exit safe mode."
          ],
          "\n"
        )
      else
        Enum.join(
          [
            "## Runtime status",
            "Mode: safe (product plugins and children are stopped; bare server and chat remain active)",
            line("Last error", format_last_error(last_error)),
            "Fix the failing product code in `lib/`, run `mix test`, and call the `product` tool " <>
              "(`action: \"reload\"` if needed, then `action: \"restart_full\"`) to restore full mode."
          ],
          "\n"
        )
      end
    else
      _other -> nil
    end
  end

  # Harness providers (Claude Code, Codex) send trailing `:user` messages and
  # ignore `Context.system`. Inject an ephemeral (id-less) user message before
  # the trailing user prompt so every provider sees safe-mode status without
  # persisting it to the transcript.
  defp prepend_runtime_status(messages, nil), do: messages
  defp prepend_runtime_status([], _status), do: []

  defp prepend_runtime_status(messages, status) do
    case Enum.reverse(messages) do
      [%Helyx.Message{role: :user} | _] = reversed ->
        {trailing_rev, before_rev} = Enum.split_while(reversed, &(&1.role == :user))
        Enum.reverse(before_rev) ++ [Helyx.Message.user(status) | Enum.reverse(trailing_rev)]

      _other ->
        messages
    end
  end

  defp supervisor(opts) do
    case Keyword.get(opts, :supervisor) do
      nil ->
        env = Helyx.PluginConfig.get(Keyword.get(opts, :core), :product_tool)
        if Keyword.keyword?(env), do: Keyword.get(env, :supervisor), else: nil

      sup ->
        sup
    end
  end

  defp fetch_status(sup) when is_atom(sup) do
    if Process.whereis(sup), do: do_fetch_status(sup), else: nil
  end

  defp fetch_status(sup), do: do_fetch_status(sup)

  defp do_fetch_status(sup) do
    Helyx.ProductSupervisor.status(sup, @status_timeout_ms)
  catch
    :exit, _reason -> nil
  end

  defp format_last_error(text) when is_binary(text), do: text
  defp format_last_error(error), do: Helyx.ProductSupervisor.format_error(error)

  defp list([]), do: "none"
  defp list(names), do: Enum.join(names, ", ")

  defp line(label, value) do
    "#{label}: " <> String.replace(Helyx.Text.cap(value, @max_value_bytes, :head), ~r/\R/u, " ")
  end
end
