defmodule Helyx.Session.Progress do
  @moduledoc false
  # Ephemeral, bounded, coalesced progress streaming for running tool calls.
  #
  # Tool Tasks write their latest bounded snapshot into a per-session ETS slot
  # and flip a 1-bit `:atomics` dirty flag so flooding progress updates from a
  # fast tool never floods `Session.Server`'s mailbox. `Session.Server` emits
  # `:tool_execution_update` immediately on the leading edge and coalesces
  # bursts on a per-call cooldown timer, clearing all state when the call ends,
  # detaches to background, or aborts.

  alias Helyx.Session.{Runs, Turn}
  alias Helyx.Session.Server.{Events, State, TurnInactivity}
  alias Helyx.UIBlock

  @max_text_bytes 16_384
  @coalesce_ms 150
  @allowed_keys [:text, :append, :ui_blocks]

  @type entry :: %{
          turn_id: String.t(),
          call_id: String.t(),
          parent_call_id: String.t() | nil,
          tool: String.t(),
          flag: :atomics.atomics_ref(),
          timer: reference() | nil,
          pending?: boolean(),
          last_emitted: map() | nil
        }

  @type task_ctx :: %{
          session: pid(),
          table: :ets.tid(),
          token: reference(),
          flag: :atomics.atomics_ref()
        }

  @doc "Maximum UTF-8 byte length of `text` in one `:tool_execution_update` event."
  @spec max_text_bytes() :: pos_integer()
  def max_text_bytes, do: @max_text_bytes

  @doc "Default coalescing interval in milliseconds per running tool call."
  @spec coalesce_ms() :: pos_integer()
  def coalesce_ms, do: @coalesce_ms

  @doc "Creates the per-session ETS table owned by `Session.Server`."
  @spec new_table() :: :ets.tid()
  def new_table, do: :ets.new(:helyx_tool_progress, [:set, :public, write_concurrency: true])

  @doc "Registers a running tool call for progress streaming and returns `{token, task_ctx, state}`."
  @spec register(State.t(), String.t(), String.t(), String.t() | nil, String.t()) ::
          {reference(), task_ctx(), State.t()}
  def register(%State{runs: runs} = state, turn_id, call_id, parent_call_id, tool_name) do
    table = runs.progress_table || new_table()
    token = make_ref()
    flag = :atomics.new(1, signed: false)

    entry = %{
      turn_id: turn_id,
      call_id: call_id,
      parent_call_id: parent_call_id,
      tool: tool_name,
      flag: flag,
      timer: nil,
      pending?: false,
      last_emitted: nil
    }

    task_ctx = %{session: self(), table: table, token: token, flag: flag}

    runs = %{
      runs
      | progress_table: table,
        progress: Map.put(runs.progress, token, entry)
    }

    {token, task_ctx, %{state | runs: runs}}
  end

  @doc """
  Called from a running tool Task by `Helyx.Tool.progress/1`.

  No-op outside a running tool call (or after `Helyx.Tool.started/1`). Validates
  and bounds the update in the caller Task before writing the ETS slot.
  """
  @spec emit_from_task(String.t() | keyword() | map()) :: :ok
  def emit_from_task(input) do
    case Process.get(:helyx_progress) do
      %{session: session, table: table, token: token, flag: flag} ->
        case normalize_input(input) do
          :noop ->
            :ok

          {:ok, payload} ->
            publish(session, table, token, flag, payload)
        end

      nil ->
        # Still validate shape when passed bad arguments? Only skip I/O outside a call
        # so standalone tool unit tests calling `Bash.run/2` work cleanly with zero overhead.
        :ok
    end
  end

  @doc "Handles `{:tool_progress, token}` in `Session.Server`."
  @spec handle_update(State.t(), reference()) :: State.t()
  def handle_update(%State{runs: %Runs{progress: progress}} = state, token) do
    case Map.get(progress, token) do
      nil ->
        state

      entry ->
        if active_turn?(state, entry.turn_id) do
          dispatch_update(state, token, entry)
        else
          clear_token(state, token)
        end
    end
  end

  @doc "Handles `{:tool_progress_flush, token}` in `Session.Server`."
  @spec handle_flush(State.t(), reference()) :: State.t()
  def handle_flush(%State{runs: %Runs{progress: progress}} = state, token) do
    case Map.get(progress, token) do
      nil ->
        state

      entry ->
        if active_turn?(state, entry.turn_id) do
          dispatch_flush(state, token, entry)
        else
          clear_token(state, token)
        end
    end
  end

  @doc "Clears one progress registration, cancelling its timer and deleting its ETS slot."
  @spec clear_token(State.t(), reference() | nil) :: State.t()
  def clear_token(state, nil), do: state

  def clear_token(
        %State{runs: %Runs{progress: progress, progress_table: table} = runs} = state,
        token
      ) do
    case Map.pop(progress, token) do
      {nil, _progress} ->
        state

      {entry, rest} ->
        cancel_entry(table, token, entry)
        %{state | runs: %{runs | progress: rest}}
    end
  end

  @doc "Clears progress registrations for a list of tokens."
  @spec clear_tokens(State.t(), [reference() | nil]) :: State.t()
  def clear_tokens(state, tokens), do: Enum.reduce(tokens, state, &clear_token(&2, &1))

  @doc "Clears all progress registrations belonging to `call_id` (top-level or nested children)."
  @spec clear_call(State.t(), String.t()) :: State.t()
  def clear_call(%State{runs: %Runs{progress: progress}} = state, call_id) do
    tokens =
      for {token, entry} <- progress,
          entry.call_id == call_id or entry.parent_call_id == call_id,
          do: token

    clear_tokens(state, tokens)
  end

  @doc "Clears all progress registrations for `turn_id`."
  @spec clear_turn(State.t(), String.t()) :: State.t()
  def clear_turn(%State{runs: %Runs{progress: progress}} = state, turn_id) do
    tokens = for {token, %{turn_id: ^turn_id}} <- progress, do: token
    clear_tokens(state, tokens)
  end

  @doc "Repairs UTF-8 and keeps at most the last `max_bytes` bytes on a clean UTF-8 boundary."
  @spec tail_utf8(binary(), pos_integer()) :: String.t()
  def tail_utf8(bin, max_bytes \\ @max_text_bytes) when is_binary(bin) and max_bytes > 0 do
    slice =
      if byte_size(bin) > max_bytes,
        do: bin |> binary_part(byte_size(bin) - max_bytes, max_bytes) |> drop_leading_cont(),
        else: bin

    repaired = if String.valid?(slice), do: slice, else: String.replace_invalid(slice)

    if byte_size(repaired) <= max_bytes do
      repaired
    else
      repaired
      |> binary_part(byte_size(repaired) - max_bytes, max_bytes)
      |> drop_leading_cont()
    end
  end

  # Caller-side normalization

  defp normalize_input(text) when is_binary(text) do
    normalize_opts(text: text)
  end

  defp normalize_input(opts) when is_list(opts) do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "Helyx.Tool.progress/1 expects a binary, keyword list, or map")

    normalize_opts(opts)
  end

  defp normalize_input(opts) when is_map(opts) and not is_struct(opts) do
    normalize_opts(Map.to_list(opts))
  end

  defp normalize_input(_other) do
    raise ArgumentError, "Helyx.Tool.progress/1 expects a binary, keyword list, or map"
  end

  defp normalize_opts(pairs) do
    for {key, _val} <- pairs do
      unless key in @allowed_keys do
        raise ArgumentError,
              "unknown Helyx.Tool.progress/1 key #{inspect(key)}; expected :text, :append, or :ui_blocks"
      end
    end

    has_text? = Keyword.has_key?(pairs, :text)
    has_append? = Keyword.has_key?(pairs, :append)

    if has_text? and has_append? do
      raise ArgumentError, "Helyx.Tool.progress/1 cannot specify both :text and :append"
    end

    text = resolve_text(pairs, has_text?, has_append?)
    ui_blocks = resolve_ui_blocks(pairs)

    payload =
      %{}
      |> maybe_put(:text, text)
      |> maybe_put(:ui_blocks, ui_blocks)

    if map_size(payload) == 0, do: :noop, else: {:ok, payload}
  end

  defp resolve_text(pairs, true, false) do
    case Keyword.fetch!(pairs, :text) do
      nil ->
        nil

      text when is_binary(text) ->
        trimmed = tail_utf8(text, @max_text_bytes)
        Process.put(:helyx_progress_tail, trimmed)
        if trimmed == "", do: nil, else: trimmed

      _other ->
        raise ArgumentError, "Helyx.Tool.progress/1 :text must be a binary or nil"
    end
  end

  defp resolve_text(pairs, false, true) do
    case Keyword.fetch!(pairs, :append) do
      "" ->
        nil

      chunk when is_binary(chunk) ->
        prev = Process.get(:helyx_progress_tail, "")
        next = tail_utf8(prev <> chunk, @max_text_bytes)
        Process.put(:helyx_progress_tail, next)
        if next == "", do: nil, else: next

      _other ->
        raise ArgumentError, "Helyx.Tool.progress/1 :append must be a binary"
    end
  end

  defp resolve_text(_pairs, false, false), do: nil

  defp resolve_ui_blocks(pairs) do
    case Keyword.fetch(pairs, :ui_blocks) do
      :error ->
        nil

      {:ok, nil} ->
        nil

      {:ok, []} ->
        nil

      {:ok, blocks} when is_list(blocks) ->
        case UIBlock.check_list(blocks) do
          {:ok, checked} ->
            checked

          :error ->
            raise ArgumentError,
                  "Helyx.Tool.progress/1 :ui_blocks failed Helyx.UIBlock.check_list/1"
        end

      {:ok, _other} ->
        raise ArgumentError,
              "Helyx.Tool.progress/1 :ui_blocks must be a list of Helyx.UIBlock maps"
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp publish(session, table, token, flag, payload) do
    :ets.insert(table, {token, payload})

    if :atomics.compare_exchange(flag, 1, 0, 1) == :ok do
      send(session, {:tool_progress, token})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  # Session.Server coalescing

  defp active_turn?(%State{phase: %{turn: %Turn{id: turn_id}}}, turn_id), do: true
  defp active_turn?(_state, _turn_id), do: false

  defp dispatch_update(state, token, %{timer: nil} = entry) do
    emit_and_arm(state, token, entry)
  end

  defp dispatch_update(%State{runs: runs} = state, token, entry) do
    %{state | runs: %{runs | progress: Map.put(runs.progress, token, %{entry | pending?: true})}}
  end

  defp dispatch_flush(state, token, entry) do
    dirty? = entry.pending? or :atomics.get(entry.flag, 1) == 1

    if dirty? do
      emit_and_arm(state, token, %{entry | timer: nil, pending?: false})
    else
      put_entry(state, token, %{entry | timer: nil, pending?: false})
    end
  end

  defp emit_and_arm(%State{runs: runs} = state, token, entry) do
    # Clear the atomic dirty flag BEFORE reading ETS so any concurrent write
    # after our lookup flips 0 -> 1 and schedules the next flush.
    :atomics.put(entry.flag, 1, 0)

    case lookup_payload(runs.progress_table, token) do
      {:ok, payload} when payload != entry.last_emitted ->
        data = event_data(entry, payload)

        state =
          state
          |> TurnInactivity.touch()
          |> Events.emit(entry.turn_id, :tool_execution_update, data)

        timer = Process.send_after(self(), {:tool_progress_flush, token}, runs.progress_ms)
        put_entry(state, token, %{entry | timer: timer, pending?: false, last_emitted: payload})

      _unchanged_or_missing ->
        put_entry(state, token, %{entry | timer: nil, pending?: false})
    end
  end

  defp event_data(entry, payload) do
    base = %{call_id: entry.call_id, tool: entry.tool}

    base =
      if entry.parent_call_id,
        do: Map.put(base, :parent_call_id, entry.parent_call_id),
        else: base

    Map.merge(base, payload)
  end

  defp lookup_payload(nil, _token), do: :missing

  defp lookup_payload(table, token) do
    case :ets.lookup(table, token) do
      [{^token, payload}] -> {:ok, payload}
      [] -> :missing
    end
  rescue
    ArgumentError -> :missing
  end

  defp put_entry(%State{runs: runs} = state, token, entry),
    do: %{state | runs: %{runs | progress: Map.put(runs.progress, token, entry)}}

  defp cancel_entry(table, token, entry) do
    if entry.timer, do: Process.cancel_timer(entry.timer)

    if table do
      try do
        :ets.delete(table, token)
      rescue
        ArgumentError -> :ok
      end
    end
  end

  defp drop_leading_cont(<<2::2, _::6, rest::binary>>), do: drop_leading_cont(rest)
  defp drop_leading_cont(bin), do: bin
end
