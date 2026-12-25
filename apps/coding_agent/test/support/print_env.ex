defmodule CodingAgent.Test.PrintEnv do
  @moduledoc false
  # Isolates `CodingAgent.Print.main/2` in tests: provides a fake TTY group
  # leader so `Print.prompt/1` never blocks on a non-TTY pipe under `dejatest`
  # or CI, and restores `:erl_signal_server`, SIGHUP, and `:logger` afterwards.

  def run(fun) do
    {:ok, log} = :logger.get_handler_config(:default)
    tty = spawn_link(&tty_loop/0)
    old = Process.group_leader()
    Process.group_leader(self(), tty)

    try do
      fun.()
    after
      Process.group_leader(self(), old)
      Process.unlink(tty)
      Process.exit(tty, :kill)
      reset_signals()
      :ok = :os.set_signal(:sighup, :default)
      _ = :logger.remove_handler(:default)
      :ok = :logger.add_handler(:default, :logger_std_h, log)
    end
  end

  defp tty_loop do
    receive do
      {:io_request, from, reply_as, :getopts} ->
        send(from, {:io_reply, reply_as, [binary: true, encoding: :unicode, stdin: true]})
        tty_loop()

      {:io_request, from, reply_as, {:put_chars, _encoding, _chars}} ->
        send(from, {:io_reply, reply_as, :ok})
        tty_loop()

      {:io_request, from, reply_as, _other} ->
        send(from, {:io_reply, reply_as, {:error, :enotsup}})
        tty_loop()
    end
  end

  defp reset_signals do
    handlers = :gen_event.which_handlers(:erl_signal_server)

    for _ <- Enum.filter(handlers, &(&1 == CodingAgent.Print.Signal)),
        do: :gen_event.delete_handler(:erl_signal_server, CodingAgent.Print.Signal, [])

    for _ <- Enum.filter(handlers, &(&1 == :erl_signal_handler)),
        do: :gen_event.delete_handler(:erl_signal_server, :erl_signal_handler, [])

    :ok = :gen_event.add_handler(:erl_signal_server, :erl_signal_handler, [])
  end
end
