defmodule Helyx.Provider.ClaudeCode.Program do
  @moduledoc false

  alias Helyx.HarnessIO
  alias Helyx.HarnessIO.Stream
  alias Helyx.Provider.ClaudeCode.State

  # The `=` form keeps a value that starts with a dash a value (#478).
  # Claude Code runs with its own native tools, settings, and prompt
  # (ADR 0016). The stored id holds the digest of these flags.
  @flags ~w(--output-format stream-json --verbose --include-partial-messages --input-format
            stream-json --permission-mode bypassPermissions)

  def resume(opts) do
    with {:ok, options} <- HarnessIO.options(opts),
         do: {:ok, options, HarnessIO.resumable(opts[:resume_id], @flags)}
  end

  def stored_id(id), do: HarnessIO.session_id(id, @flags)

  # The resume id event of a fresh harness session; none with no stored
  # state, which has nothing to resume.
  def resume_events(%State{persist?: false}, _turn_id, _cut), do: []

  def resume_events(state, turn_id, cut),
    do: [{:event, turn_id, {:resume_id, stored_id(state.session_id), cut}}]

  def ensure(%State{stream: %Stream{port: port}} = state) when port != nil, do: state
  def ensure(%State{stream: %Stream{port: nil}} = state), do: start(state)

  def replace(state, fields) do
    if state.stream.port, do: HarnessIO.stop(state)

    keep = [
      exe: state.exe,
      model: state.model,
      cwd: state.cwd,
      persist?: state.persist?,
      stream: %Stream{handles: state.stream.handles, env: state.stream.env}
    ]

    struct!(State, Keyword.merge(keep, fields))
  end

  # `--no-session-persistence` has no stored id, so it is not in the digest.
  def start(state) do
    id = state.resume || uuid()
    session = if state.resume, do: "--resume=" <> id, else: "--session-id=" <> id
    persist = if state.persist?, do: [], else: ["--no-session-persistence"]
    flags = @flags ++ persist ++ ["--model=" <> state.model, session]
    HarnessIO.launch(state.exe, flags, state.cwd, %{state | session_id: id})
  end

  # A random version 4 UUID: `--session-id` takes only a UUID.
  def uuid do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)
    hex = Base.encode16(<<a::48, 4::4, b::12, 2::2, c::62>>, case: :lower)
    <<p1::binary-8, p2::binary-4, p3::binary-4, p4::binary-4, p5::binary-12>> = hex
    Enum.join([p1, p2, p3, p4, p5], "-")
  end
end
