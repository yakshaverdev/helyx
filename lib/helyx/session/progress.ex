defmodule Helyx.Session.Progress do
  @moduledoc false
  # Ephemeral, bounded, coalesced progress streaming for running tool calls.
  #
  # Tool Tasks copy at most a bounded raw tail (16 KiB + 3 UTF-8 boundary bytes)
  # into a per-session ETS slot and flip a 1-bit `:atomics` dirty flag so fast
  # tools never flood `Session.Server`'s mailbox or share giant parent binaries.
  # `Session.Server` repairs UTF-8 on emission at most once per cooldown interval,
  # deduplicates identical snapshots while preserving rate-limiting, and deletes
  # ETS slots only after confirmed task shutdown.

  alias Helyx.Session.{Runs, Turn}
  alias Helyx.Session.Server.{Events, State, TurnInactivity}
  alias Helyx.UIBlock

  @max_text_bytes 16_384
  @raw_tail_bytes @max_text_bytes + 3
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

  Validates argument shape unconditionally (so standalone tool tests catch bad
  calls), then no-ops when called outside a running tool call or after
  `Helyx.Tool.started/1` detaches to background.
  """
  @spec emit_from_task(String.t() | keyword() | map()) :: :ok
  def emit_from_task(input) do
    case Process.get(:helyx_progress) do
      %{session: session, table: table, token: token, flag: flag} ->
        case normalize_input(input) do
          :noop -> :ok
          {:ok, payload} -> publish(session, table, token, flag, payload)
        end

      nil ->
        validate_shape!(input)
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
        delete_slot(table, token)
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

  @doc """
  Repairs UTF-8 and keeps at most the last `max_bytes` bytes on a clean UTF-8
  boundary, returning an owned binary that does not retain any larger parent.
  """
  @spec tail_utf8(binary(), pos_integer()) :: String.t()
  def tail_utf8(bin, max_bytes \\ @max_text_bytes) when is_binary(bin) and max_bytes > 0 do
    slice =
      if byte_size(bin) > max_bytes,
        do: bin |> binary_part(byte_size(bin) - max_bytes, max_bytes) |> drop_leading_cont(3),
        else: bin

    repaired = if String.valid?(slice), do: slice, else: String.replace_invalid(slice)

    trimmed =
      if byte_size(repaired) <= max_bytes do
        repaired
      else
        repaired
        |> binary_part(byte_size(repaired) - max_bytes, max_bytes)
        |> drop_leading_cont(3)
      end

    :binary.copy(trimmed)
  end

  # Caller-side validation and fast raw-tail buffering (no UTF-8 scan per chunk)

  defp validate_shape!(text) when is_binary(text), do: :ok

  defp validate_shape!(opts) when is_list(opts) do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "Helyx.Tool.progress/1 expects a binary, keyword list, or map")

    validate_pairs!(opts)
  end

  defp validate_shape!(opts) when is_map(opts) and not is_struct(opts),
    do: validate_pairs!(Map.to_list(opts))

  defp validate_shape!(_other),
    do: raise(ArgumentError, "Helyx.Tool.progress/1 expects a binary, keyword list, or map")

  defp validate_pairs!(pairs) do
    for {key, _val} <- pairs do
      unless key in @allowed_keys do
        raise ArgumentError,
              "unknown Helyx.Tool.progress/1 key #{inspect(key)}; expected :text, :append, or :ui_blocks"
      end
    end

    if Keyword.has_key?(pairs, :text) and Keyword.has_key?(pairs, :append) do
      raise ArgumentError, "Helyx.Tool.progress/1 cannot specify both :text and :append"
    end

    validate_text_arg!(Keyword.get(pairs, :text), :text)
    validate_append_arg!(Keyword.fetch(pairs, :append))
    _ = resolve_ui_blocks(pairs)
    :ok
  end

  defp validate_text_arg!(nil, _key), do: :ok
  defp validate_text_arg!(bin, _key) when is_binary(bin), do: :ok

  defp validate_text_arg!(_other, key),
    do: raise(ArgumentError, "Helyx.Tool.progress/1 #{inspect(key)} must be a binary or nil")

  defp validate_append_arg!(:error), do: :ok
  defp validate_append_arg!({:ok, bin}) when is_binary(bin), do: :ok

  defp validate_append_arg!(_other),
    do: raise(ArgumentError, "Helyx.Tool.progress/1 :append must be a binary")

  defp normalize_input(text) when is_binary(text) do
    if text == "" do
      Process.put(:helyx_progress_tail, "")
      :noop
    else
      raw = copy_raw_tail(text)
      Process.put(:helyx_progress_tail, raw)
      {:ok, %{raw_text: raw}}
    end
  end

  defp normalize_input(opts) when is_list(opts) do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "Helyx.Tool.progress/1 expects a binary, keyword list, or map")

    normalize_opts(opts)
  end

  defp normalize_input(opts) when is_map(opts) and not is_struct(opts),
    do: normalize_opts(Map.to_list(opts))

  defp normalize_input(_other),
    do: raise(ArgumentError, "Helyx.Tool.progress/1 expects a binary, keyword list, or map")

  defp normalize_opts(pairs) do
    validate_pairs!(pairs)
    raw_text = resolve_raw_text(pairs)
    ui_blocks = resolve_ui_blocks(pairs)

    payload =
      %{}
      |> maybe_put(:raw_text, raw_text)
      |> maybe_put(:ui_blocks, ui_blocks)

    if map_size(payload) == 0, do: :noop, else: {:ok, payload}
  end

  defp resolve_raw_text(pairs) do
    cond do
      Keyword.has_key?(pairs, :text) ->
        case Keyword.fetch!(pairs, :text) do
          nil ->
            nil

          "" ->
            Process.put(:helyx_progress_tail, "")
            nil

          text ->
            raw = copy_raw_tail(text)
            Process.put(:helyx_progress_tail, raw)
            raw
        end

      Keyword.has_key?(pairs, :append) ->
        case Keyword.fetch!(pairs, :append) do
          "" ->
            nil

          chunk ->
            prev = Process.get(:helyx_progress_tail, "")
            next = keep_raw_tail(prev <> chunk)
            Process.put(:helyx_progress_tail, next)
            copy_raw_tail(next)
        end

      true ->
        nil
    end
  end

  # Amortize raw tail trimming at 2x the raw window; keep raw bytes so multi-byte
  # UTF-8 characters split across `:append` chunks reassemble cleanly before repair.
  defp keep_raw_tail(bin) when byte_size(bin) <= 2 * @raw_tail_bytes, do: bin

  defp keep_raw_tail(bin),
    do: :binary.copy(binary_part(bin, byte_size(bin) - @raw_tail_bytes, @raw_tail_bytes))

  # Always copy the published slice so ETS never pins a large caller binary (e.g. Bash's 400 KB tail).
  defp copy_raw_tail(bin) when byte_size(bin) <= @raw_tail_bytes, do: :binary.copy(bin)

  defp copy_raw_tail(bin),
    do: :binary.copy(binary_part(bin, byte_size(bin) - @raw_tail_bytes, @raw_tail_bytes))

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
            detach_binaries(checked)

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

  # Session.Server coalescing and emission-time UTF-8 repair

  defp active_turn?(%State{phase: %{turn: %Turn{id: turn_id}}}, turn_id), do: true
  defp active_turn?(_state, _turn_id), do: false

  defp dispatch_update(state, token, %{timer: nil} = entry), do: emit_and_arm(state, token, entry)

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

    case lookup_and_prepare(runs.progress_table, token) do
      {:ok, payload} when payload != entry.last_emitted ->
        data = event_data(entry, payload)

        state =
          state
          |> TurnInactivity.touch()
          |> Events.emit(entry.turn_id, :tool_execution_update, data)

        timer = Process.send_after(self(), {:tool_progress_flush, token}, runs.progress_ms)
        put_entry(state, token, %{entry | timer: timer, pending?: false, last_emitted: payload})

      {:ok, _unchanged} ->
        # Still arm cooldown so repeated identical updates cannot spam Session.Server.
        timer = Process.send_after(self(), {:tool_progress_flush, token}, runs.progress_ms)
        put_entry(state, token, %{entry | timer: timer, pending?: false})

      :missing ->
        # Still arm cooldown so an empty or unemittable slot cannot bypass coalescing.
        timer = Process.send_after(self(), {:tool_progress_flush, token}, runs.progress_ms)
        put_entry(state, token, %{entry | timer: timer, pending?: false})
    end
  end

  defp lookup_and_prepare(nil, _token), do: :missing

  defp lookup_and_prepare(table, token) do
    case :ets.lookup(table, token) do
      [{^token, raw_payload}] -> prepare_payload(raw_payload)
      [] -> :missing
    end
  rescue
    ArgumentError -> :missing
  end

  defp prepare_payload(raw_payload) do
    text =
      case Map.get(raw_payload, :raw_text) do
        bin when is_binary(bin) ->
          repaired = tail_utf8(bin, @max_text_bytes)
          if repaired == "", do: nil, else: repaired

        nil ->
          nil
      end

    ui_blocks = Map.get(raw_payload, :ui_blocks)

    payload =
      %{}
      |> maybe_put(:text, text)
      |> maybe_put(:ui_blocks, ui_blocks)

    if map_size(payload) == 0, do: :missing, else: {:ok, payload}
  end

  defp event_data(entry, payload) do
    base = %{call_id: entry.call_id, tool: entry.tool}

    base =
      if entry.parent_call_id,
        do: Map.put(base, :parent_call_id, entry.parent_call_id),
        else: base

    Map.merge(base, payload)
  end

  defp put_entry(%State{runs: runs} = state, token, entry),
    do: %{state | runs: %{runs | progress: Map.put(runs.progress, token, entry)}}

  defp cancel_entry(table, token, entry) do
    if entry.timer, do: Process.cancel_timer(entry.timer)
    delete_slot(table, token)
  end

  defp delete_slot(nil, _token), do: :ok

  defp delete_slot(table, token) do
    :ets.delete(table, token)
    :ok
  rescue
    ArgumentError -> :ok
  end

  # A single UTF-8 code point has at most 3 continuation bytes; bounding the skip
  # ensures repeated raw 0x80..0xBF streams repair to U+FFFD instead of emptying.
  defp drop_leading_cont(<<2::2, _::6, rest::binary>>, n) when n > 0,
    do: drop_leading_cont(rest, n - 1)

  defp drop_leading_cont(bin, _n), do: bin

  defp detach_binaries(bin) when is_binary(bin), do: :binary.copy(bin)
  defp detach_binaries(list) when is_list(list), do: Enum.map(list, &detach_binaries/1)

  defp detach_binaries(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {detach_binaries(k), detach_binaries(v)} end)
  end

  defp detach_binaries(other), do: other
end
