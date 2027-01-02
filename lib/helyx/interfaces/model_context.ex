defmodule Helyx.ModelContext do
  @moduledoc """
  Builds the context a provider sees on one call.

  The session passes a base `Helyx.Context` containing the transcript and tools
  to `build/2`, which returns the context to send. Place stable instructions in
  `context.system` (ordered most static first, session-specific last) and
  per-turn dynamic state (runtime mode notices, live workspace reminders) in
  `context.ephemeral` so prompt caches stay intact across turns. `opts` carries `:core`,
  `:session_id`, `:turn_id`, `:cwd`, `:model` (the turn's `Helyx.ModelRef`),
  `:session_dir` (the session's storage folder under Core's `:sessions_dir`, or
  `nil` when unsaved), `:summary` (the stored `Helyx.Summary` or `nil`), and
  `:deadline`. Messages added by the plugin have no `id`, letting
  `Helyx.Compaction` distinguish them from transcript messages.

  `:deadline` is the monotonic time in milliseconds at which the session kills
  the prepare Task (10,000 ms from start). `build/2` and
  `Helyx.Compaction.compact/2` share this budget; exceeding it fails the turn
  with `:context_timeout`. Plugins calling slow external services should bound
  their own timeouts ahead of `:deadline`.

  A Core can register multiple ModelContext plugins; a session uses the one
  named in `:model_context` or the first registered.

  The optional `user_text/2` replaces the checked text of a user message.
  """

  @callback build(context :: Helyx.Context.t(), opts :: keyword()) :: Helyx.Context.t()

  @doc """
  The text of a user message, in place of the text that the caller gives.

  Core calls it for each text of `Helyx.Session.prompt/3`, `steer/3`, and
  `follow_up/3` whose origin is the user (the default origin, kind `:user`),
  after the text checks. A text of another origin, such as one of product
  code or of a hook, is not passed. `opts` has `:core`, `:session_id`, and
  `:cwd`. It runs in the process of the caller, so the caller's own deadline
  bounds it. A return that is not a binary is a contract break and raises in
  the caller. The returned text takes the checks of a text again, valid UTF-8
  and at most 4 MiB, with their usual errors.
  """
  @callback user_text(text :: String.t(), opts :: keyword()) :: String.t()
  @optional_callbacks user_text: 2
end
