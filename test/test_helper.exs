# `:slow` tests wait real seconds: `HELYX_SLOW=1` includes them, as
# the merge gate of `/orchestrate` does (#295).
# One cap for every wait that must happen, `assert_receive` and the support
# helpers alike (`Helyx.Test.Events.wait_ms/0`). Only a failing test waits
# this long, so it is far above any delay that load makes: the precommit
# runs every project with Dialyzer and Credo at once (#295). A wait that
# must not happen keeps its own stated margin.
# The Credo check tests need the services of Credo. A start in a module's
# setup_all ends with that module, while other modules still run.
{:ok, _} = Application.ensure_all_started(:credo)
# The process that runs this file lives until the last test ends.
Helyx.Test.Released.new()

# Disable ANSI escapes in captured logs so tests pass identically inside a PTY.
Application.put_env(:logger, :default_formatter, colors: [enabled: false])

exclude = if System.get_env("HELYX_SLOW") == "1", do: [:integration], else: [:slow, :integration]

ExUnit.start(
  exclude: exclude,
  assert_receive_timeout: 30_000,
  # A failed turn logs its reason (ADR 0006 §2); a test that passes shows no log.
  capture_log: true
)
