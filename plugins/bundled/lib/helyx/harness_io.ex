defmodule Helyx.HarnessIO do
  @moduledoc false

  alias Helyx.HarnessIO.Stream

  @line_max_bytes Stream.line_max_bytes()
  @replay_max_bytes 400_000
  # Claude/Codex clean up their own subprocesses on TERM, whereas KILL orphans them.
  @term_grace_ms 5_000
  @end_wait_ms 1_000
  @let_go_ms 500
  @digest_hex 16

  def line_max_bytes, do: @line_max_bytes
  def let_go_ms, do: @let_go_ms

  # Embed a digest of session-fixed settings so mismatched configs start fresh instead of resuming.
  def session_id(id, fixed), do: id <> "#" <> hex_digest(JSON.encode!(fixed), @digest_hex)

  def resumable(nil, _fixed), do: nil

  def resumable(stored, fixed) do
    [id | _] = String.split(stored, "#", parts: 2)
    if session_id(id, fixed) == stored, do: id
  end

  def find(program) do
    with {:ok, _watchdog} <- Helyx.Watchdog.executable() do
      case System.find_executable(program) do
        nil -> {:error, program <> " not found on PATH"}
        exe -> {:ok, exe}
      end
    end
  end

  def require_cwd(opts) do
    case Keyword.get(opts, :cwd) do
      cwd when is_binary(cwd) and cwd != "" -> {:ok, cwd}
      _other -> {:error, "this provider requires a working directory"}
    end
  end

  # The fast local check of `providers.list`: a harness needs its program on PATH and the watchdog.
  # The CLI controls its own auth and billing (plan, API key, cloud account), so harness
  # models report `:unknown` ("Managed by provider") rather than assuming a subscription.
  def status(program, catalog_id \\ nil, effort \\ nil, core \\ nil) do
    models = Helyx.ModelInfo.Catalog.entries(catalog_id, core)

    %{
      kind: :harness,
      available: match?({:ok, _exe}, find(program)),
      models: Enum.map(models, &elem(&1, 0)),
      model_info: Helyx.ModelInfo.listing(models, :unknown, effort)
    }
  end

  defp start(argv, cwd, input, state, opts) do
    state = let_go(state)
    %{stream: %Stream{handles: held}} = state

    case Helyx.Watchdog.start(argv, cwd, input, opts) do
      {:started, port, _pre, handles} ->
        update(state, port: port, handles: held ++ handles)

      {:error, reason} ->
        update(state, terminal: {:error, {:not_started, reason}})
    end
  end

  # Release prior program handles before launching a replacement so holds don't accumulate.
  defp let_go(%{stream: %Stream{handles: []}} = state), do: state

  defp let_go(%{stream: %Stream{handles: handles}} = state) do
    left = release(handles, :cancel, System.monotonic_time(:millisecond) + @let_go_ms)
    gone = handles -- left
    if gone != [], do: Helyx.Tool.unhold(gone)
    update(state, handles: left)
  end

  def update(%{stream: stream} = state, fields),
    do: %{state | stream: struct!(stream, fields)}

  def launch(exe, args, cwd, %{stream: %Stream{env: env}} = state, opts \\ []) do
    ["/bin/sh", "-c", ~S(exec "$0" "$@" 2>/dev/null), exe | args]
    |> start(cwd, :open, state, Keyword.merge([grace_ms: @term_grace_ms, env: env], opts))
  end

  def stop(%{stream: %Stream{port: port}}), do: Helyx.Watchdog.close(port)

  # Wait for the old process to exit before launching a replacement on the same harness session.
  def finish(%{stream: %Stream{port: port}} = state) do
    end_input(state)

    receive do
      {^port, {:exit_status, _status}} -> :ok
    after
      @end_wait_ms ->
        stop(state)
        {:error, :program_not_ended}
    end
  end

  def write(%{stream: %Stream{port: port}}, data), do: Helyx.Watchdog.write(port, data)

  def close(state, from) do
    end_input(state)
    update(state, closing: from)
  end

  defp end_input(state), do: write(state, <<0>>)

  # Always TERM first (even on `:deliver`) so the harness can terminate its own child commands.
  def release(handles, :deliver, deadline), do: release(handles, :cancel, deadline)

  def release(handles, mode, deadline),
    do: Helyx.Watchdog.Group.release(handles, mode, deadline, grace_ms: @term_grace_ms)

  def port_message({port, {:data, data}}, %{stream: %Stream{port: port}} = state, decode) do
    {events, state} = lines(data, state, decode)
    {:lines, events, state}
  end

  def port_message(
        {port, {:exit_status, status}},
        %{stream: %Stream{port: port}} = state,
        _decode
      ),
      do: exited(status, state)

  def port_message(_message, _state, _decode), do: :other

  defp exited(status, %{stream: %Stream{closing: nil}}), do: {:exit, status}
  defp exited(_status, %{stream: %Stream{closing: from}}), do: {:closed, from}

  def lines(_data, %{stream: %Stream{terminal: terminal}} = state, _decode)
      when terminal != nil,
      do: {[], state}

  def lines(data, %{stream: %Stream{} = stream} = state, decode) do
    case Stream.next_line(stream, data) do
      {:error, :line_over_limit} ->
        {[], update(state, terminal: {:error, {:line_over_limit, @line_max_bytes}})}

      {:more, stream} ->
        {[], %{state | stream: stream}}

      {:line, line, rest, stream} ->
        state = %{state | stream: stream}

        {events, state} =
          case Helyx.JSON.decode(line) do
            {:ok, %{} = object} -> decode.(object, state)
            _ -> {[], state}
          end

        {more, state} = lines(rest, state, decode)
        {events ++ more, state}
    end
  end

  def options(opts) do
    with {:ok, persist?} <- persist(opts),
         {:ok, env} <- env(opts),
         do: {:ok, [persist?: persist?, stream: %Stream{env: env}]}
  end

  def persist(opts) do
    case {Keyword.get(opts, :persist, true), opts[:resume_id]} do
      {false, nil} -> {:ok, false}
      {false, _id} -> {:error, :no_state_resume}
      {true, _id} -> {:ok, true}
      _other -> {:error, {:invalid_option, :persist}}
    end
  end

  # Variables `/bin/sh` or macOS overwrite during launch, rejected from `:env`.
  @shell_names ~w(BASH BASHOPTS BASHPID BASH_ARGV0 BASH_COMMAND BASH_EXECUTION_STRING
                  BASH_MONOSECONDS BASH_SUBSHELL BASH_VERSINFO BASH_VERSION CDPATH COMP_WORDBREAKS
                  ENV EPOCHREALTIME EPOCHSECONDS HISTCMD IFS LINENO OLDPWD OPTERR OPTIND
                  POSIXLY_CORRECT PPID PS1 PS2 PS4 PWD RANDOM SHELLOPTS SHLVL SRANDOM XPC_FLAGS
                  XPC_SERVICE_NAME)

  # Reject empty values (Port.open treats them as unset) and NUL bytes (Port.open raises).
  def env(opts) do
    with env when is_map(env) <- Keyword.get(opts, :env, %{}),
         entries = Map.to_list(env),
         true <- Enum.all?(entries, &env_entry?/1) do
      {:ok, entries}
    else
      _other -> {:error, {:invalid_option, :env}}
    end
  end

  defp env_entry?({name, value}) do
    is_binary(name) and name =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/ and name not in @shell_names and
      is_binary(value) and value != "" and String.valid?(value) and
      not String.contains?(value, <<0>>)
  end

  def no_history(provider), do: compaction_failed(provider, "no history in the program yet")

  def compaction_failed(provider, text),
    do: {:error, %Helyx.ProviderError{provider: provider, kind: :compaction_failed, text: text}}

  def split_prompt(messages, ephemeral \\ []) do
    {prompt, history} = messages |> Enum.reverse() |> Enum.split_while(&(&1.role == :user))

    # Prepend ephemeral reminders BEFORE the trailing user messages so harness
    # CLIs (like Claude Code) still recognize slash commands in the last text block.
    prompt =
      case Helyx.Context.render_ephemeral(ephemeral) do
        nil -> Enum.reverse(prompt)
        text -> [Helyx.Message.user(text) | Enum.reverse(prompt)]
      end

    {prompt, Enum.reverse(history)}
  end

  def cap_replay(entries, total, encode, overhead \\ 0) do
    {closed, open} = Enum.split(entries, open_start(entries))
    open = encode_entries(open, encode)
    open_bytes = overhead + Enum.sum(Enum.map(open, &entry_bytes/1))

    if open_bytes > @replay_max_bytes do
      {:error, {:replay_over_limit, open_bytes}}
    else
      {closed, _bytes} = keep_closed(Enum.reverse(closed), open_bytes, encode)
      kept = Enum.drop_while(closed ++ open, &(not elem(&1, 3)))
      {:ok, iodata(kept), total - Enum.sum(Enum.map(kept, &elem(&1, 2)))}
    end
  end

  defp encode_entries(entries, encode),
    do: for({group, n, start?} <- entries, do: {group, encode.(group), n, start?})

  defp entry_bytes({_group, data, _n, _start?}), do: bytes(data)

  defp keep_closed(entries, bytes, encode) do
    Enum.reduce_while(entries, {[], bytes}, fn {group, n, start?}, {kept, bytes} ->
      data = encode.(group)
      bytes = bytes + bytes(data)

      if bytes > @replay_max_bytes,
        do: {:halt, {kept, bytes}},
        else: {:cont, {[{group, data, n, start?} | kept], bytes}}
    end)
  end

  defp iodata(kept), do: for({group, data, _n, _start?} <- kept, data, do: {group, data})

  defp open_start(entries) do
    entries
    |> Enum.with_index()
    |> Enum.reduce(0, fn {{_group, _n, start?}, index}, last ->
      if start?, do: index, else: last
    end)
  end

  defp bytes(false), do: 0
  defp bytes(data), do: IO.iodata_length(data)

  def replay_error(provider, {:replay_over_limit, bytes}) do
    %Helyx.ProviderError{
      provider: provider,
      kind: :replay_over_limit,
      text:
        "the open turn is #{bytes} bytes of the replay, over the #{@replay_max_bytes}-byte bound"
    }
  end

  # Normalize cross-provider tool call IDs to the `[a-zA-Z0-9_-]{1,64}` API constraint.
  def wire_id(id) do
    if id =~ ~r/\A[a-zA-Z0-9_-]{1,64}\z/,
      do: id,
      else: "h_" <> hex_digest(id, 62)
  end

  def hex_digest(data, size),
    do: binary_part(Base.encode16(:crypto.hash(:sha256, data), case: :lower), 0, size)
end
