defmodule Helyx.Session.ProviderProcess do
  @moduledoc false
  # Runs provider callbacks in a hands Task and validates actions at the boundary.
  # Always exits with {:shutdown, reason} (never :normal) so linked helper Tasks die with it.

  alias Helyx.Message
  alias Helyx.Session.{ProviderRequest, Stream}

  @enforce_keys [:provider, :state, :session]
  defstruct [:provider, :state, :session, open: %{}]

  @type args :: %{
          provider: module(),
          model: String.t(),
          tools: [Helyx.Tool.spec()],
          opts: keyword(),
          session: pid()
        }

  @doc """
  The body of the provider process, as a fun of `tref`, the connect kill that
  the hands armed; it is cancelled after `init/3` returns, before
  `{:provider_ready, pid}` goes to the session. The process waits for `:start`
  from the session before `init/3`. The fun never returns.
  """
  @spec run(args()) :: (:timer.tref() -> no_return())
  @dialyzer {:nowarn_function, run: 1}
  def run(args) do
    fn tref ->
      # Wait for :start so {:provider_ready, pid} cannot race ahead of hands registration.
      receive do
        :start -> :ok
      end

      {:stop, reason} =
        try do
          start(args, tref)
        catch
          # Convert callback exit(:normal) so linked processes still terminate.
          :exit, :normal -> {:stop, {:exit, :normal}}
        end

      exit({:shutdown, reason})
    end
  end

  defp start(%{provider: provider, session: session} = args, tref) do
    case provider.init(args.model, args.tools, args.opts) do
      {:ok, state} ->
        :timer.cancel(tref)
        send(session, {:provider_ready, self()})
        loop(%__MODULE__{provider: provider, state: state, session: session})

      {:error, reason} ->
        {:stop, {:provider_init, reason}}

      other ->
        {:stop, {:bad_return, other}}
    end
  end

  defp loop(proc) do
    step =
      receive do
        {:provider_request, from, tref, request} ->
          provide(request, from, tref, proc)

        message ->
          case proc.provider.info(message, proc.state) do
            {:ok, [], state} -> maybe_activity(message, %{proc | state: state})
            {:ok, actions, state} -> act(actions, %{proc | state: state})
            {:stop, reason, _state} -> {:stop, {:provider_stop, reason}}
            {:stop, reason, actions, state} -> stop(reason, act(actions, %{proc | state: state}))
            other -> {:stop, {:bad_return, other}}
          end
      end

    case step do
      {:ok, proc} -> loop(proc)
      done -> done
    end
  end

  # Action contract violations take precedence over provider stop reasons.
  defp stop(reason, {:ok, _proc}), do: {:stop, {:provider_stop, reason}}
  defp stop(_reason, result), do: result

  defp provide(request, from, tref, proc) do
    kind = ProviderRequest.kind(request)
    proc = %{proc | open: Map.put(proc.open, from, {kind, tref})}

    case proc.provider.request(request, from, proc.state) do
      {:ok, actions, state} -> act(actions, %{proc | state: state})
      other -> {:stop, {:bad_return, other}}
    end
  end

  defp act([], proc), do: {:ok, proc}

  defp act([action | rest], proc) do
    case action(action, proc) do
      {:ok, proc} -> act(rest, proc)
      done -> done
    end
  end

  defp act(other, _proc), do: {:stop, {:bad_return, other}}

  defp action({:event, turn_id, :turn_start} = action, proc) do
    if Message.resume_id?(turn_id),
      do: sent(Stream.send_checked(proc.session, {:stream_event, turn_id, :turn_start}), proc),
      else: {:stop, {:bad_action, action}}
  end

  defp action({:event, turn_id, {kind, ""}}, proc)
       when is_binary(turn_id) and kind in [:text_delta, :thinking_delta],
       do: {:ok, proc}

  defp action({:event, turn_id, event}, proc) when is_binary(turn_id) do
    case Stream.check(event) do
      {:send, {:tool_request, call, bytes}, rejection} ->
        message = {:tool_request, self(), turn_id, call, bytes, rejection}
        sent(Stream.send_checked(proc.session, message), proc)

      {:send, {:approval, approval_id, call_id}, _rejection} ->
        message = {:approval, self(), turn_id, approval_id, call_id}
        sent(Stream.send_checked(proc.session, message), proc)

      {:send, {:resume_id, id, cut}, _rejection} ->
        sent(Stream.send_checked(proc.session, {:resume_id, self(), turn_id, id, cut}), proc)

      {:send, event, _rejection} ->
        sent(Stream.send_checked(proc.session, {:stream_event, turn_id, event}), proc)

      {:terminal, terminal} ->
        sent(Stream.send_checked(proc.session, {:stream_end, turn_id, terminal}), proc)

      {:bad, {:error, reason}} ->
        {:stop, reason}
    end
  end

  defp action({:need_context, turn_id} = action, proc) when is_binary(turn_id),
    do: sent(Stream.send_checked(proc.session, action), proc)

  defp action({:reply, from, value} = action, %{open: open} = proc)
       when is_map_key(open, from) do
    {{kind, tref}, open} = Map.pop!(open, from)

    if ProviderRequest.reply?(kind, value) do
      ProviderRequest.answer(proc.session, from, tref, kind, value)

      ProviderRequest.stop_after(kind, value) || {:ok, %{proc | open: open}}
    else
      {:stop, {:bad_action, action}}
    end
  end

  defp action(action, _proc), do: {:stop, {:bad_action, action}}

  defp sent(:ok, proc), do: {:ok, proc}
  defp sent({:error, reason}, _proc), do: {:stop, reason}

  # Subprocess stdout that produces no surfaced events (e.g. sub-agent or status
  # lines dropped by a harness) still proves the provider is actively working.
  defp maybe_activity({port, {:data, data}}, proc)
       when is_port(port) and data != "",
       do: sent(Stream.send_checked(proc.session, {:provider_activity, self()}), proc)

  defp maybe_activity(_message, proc), do: {:ok, proc}
end
