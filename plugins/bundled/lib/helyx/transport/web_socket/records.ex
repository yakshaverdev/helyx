defmodule Helyx.Transport.WebSocket.Records do
  @moduledoc false

  alias Helyx.Transport.WebSocket.{Ops, Outbound}

  def start_link(out, req_id, authority, auth),
    do: spawn_link(fn -> start(out, req_id, authority, auth) end)

  defp start(out, req_id, {mod, arg}, auth) do
    Outbound.slot(out)

    case subscribe(mod, arg, auth) do
      {:ok, result, hub} ->
        ref = if is_pid(hub), do: Process.monitor(hub)
        Outbound.reply(out, req_id, {:ok, result})
        loop(out, ref)

      answer ->
        reply(out, req_id, answer)
    end
  end

  defp subscribe(mod, arg, auth) do
    if function_exported?(mod, :records, 3) do
      mod.records(arg, auth, self())
    else
      {:error, "unknown_op", "unknown operation"}
    end
  catch
    :exit, _reason -> :timeout
  end

  defp reply(out, req_id, answer) do
    case answer do
      {:error, _code, _text} -> Outbound.reply(out, req_id, answer)
      {:error, code} -> Outbound.reply(out, req_id, Ops.error("records.subscribe", code))
      {:close, 4403} -> Outbound.close(out, 4403)
      :timeout -> Outbound.reply(out, req_id, Outbound.error("timeout"))
    end
  end

  defp loop(out, ref) do
    receive do
      {:record_change, change} ->
        if Outbound.add(out, %{"type" => "record", "change" => change}) == :ok,
          do: loop(out, ref)

      {:records_full, records, more} ->
        frame = %{"type" => "records", "records" => records, "more" => more}

        if Outbound.add(out, frame) == :ok, do: loop(out, ref)

      {:unsubscribe, req_id} ->
        Outbound.reply(out, req_id, {:ok, %{}})

      {:DOWN, ^ref, :process, _pid, _reason} ->
        # Drop writer in connection before sending `records_end` so immediate re-subscribe succeeds.
        send(out.conn, {:records_ended, self()})
        Outbound.add(out, %{"type" => "records_end"})
    end
  end
end
