defmodule Helyx.Compaction do
  @moduledoc """
  Shrinks the context before a provider call.

  The session invokes `compact/2` on the built context before every provider
  call. `opts` carries `:core`, `:session_id`, `:turn_id`, `:cwd`, `:model`
  (the turn's `Helyx.ModelRef`), `:session_dir` (as in
  `Helyx.ModelContext.build/2`), `:summary` (the stored `Helyx.Summary` or
  `nil`), `:instructions` (from `/compact`, else `""`), `:trigger` (`:auto`,
  `:manual`, or `nil` when summarization is disallowed), and `:deadline`
  (monotonic ms at which the prepare Task is killed, sharing the 10,000 ms
  budget with `Helyx.ModelContext.build/2`).

  Returns the context to send (preserving `system` and `ephemeral`),
  `{:summarize, %Helyx.Summary.Plan{}}` to run a summary call and rebuild, or
  `{:error, text}` to fail the build.
  """

  @callback compact(context :: Helyx.Context.t(), opts :: keyword()) ::
              Helyx.Context.t() | {:summarize, Helyx.Summary.Plan.t()} | {:error, String.t()}
end
