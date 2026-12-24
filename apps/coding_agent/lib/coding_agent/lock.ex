defmodule CodingAgent.Lock do
  @moduledoc false
  # Holds an OS flock via a perl port so the kernel releases the lock when the owner exits.

  # Nonce is passed via argv so stray perl startup warnings cannot forge a reply.
  @program ~S"""
  use Fcntl qw(:DEFAULT :flock);
  my ($nonce, $path) = @ARGV;
  $| = 1;
  sysopen(my $fh, $path, O_WRONLY | O_APPEND | O_CREAT | O_NONBLOCK)
    or do { print "$nonce error $!\n"; exit 0 };
  -f $fh or do { print "$nonce error not a regular file\n"; exit 0 };
  if (!flock($fh, LOCK_EX | LOCK_NB)) {
    print($!{EWOULDBLOCK} ? "$nonce locked\n" : "$nonce error $!\n");
    exit 0;
  }
  print "$nonce ok\n";
  sub take {
    my ($n, $buf) = (shift, '');
    while (length($buf) < $n) {
      sysread(STDIN, $buf, $n - length($buf), length($buf)) or exit 0;
    }
    $buf;
  }
  sub field { take(unpack('N', take(4))) }
  while (sysread(STDIN, my $op, 1)) {
    if ($op eq 'r') {
      my $file = field();
      print(unlink($file) || $!{ENOENT} ? "done\n" : "fail $!\n");
    } elsif ($op eq 'w') {
      my ($file, $data) = (field(), field());
      my $tmp = "$file.tmp";
      unlink($tmp);
      my $out;
      my $ok = sysopen($out, $tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600)
        && chmod(0600, $out)
        && (syswrite($out, $data) // -1) == length($data)
        && close($out)
        && rename($tmp, $file);
      my $error = "$!";
      unlink($tmp) unless $ok;
      print($ok ? "done\n" : "fail $error\n");
    } else {
      exit 0;
    }
  }
  """

  @reply_ms 5_000
  @max_output_bytes 4096
  @release_ms 1_000

  def release_ms, do: @release_ms

  def check do
    with {:ok, _perl} <- find_perl(), do: :ok
  end

  def take(path) do
    with {:ok, perl} <- find_perl() do
      nonce = Base.encode16(:crypto.strong_rand_bytes(8))

      port =
        Port.open({:spawn_executable, perl}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          {:line, @max_output_bytes},
          args: ["-e", @program, "--", nonce, Path.rootname(path) <> ".lock"]
        ])

      case read_answer(port, &answer(&1, nonce)) do
        :ok ->
          {:ok, port}

        :locked ->
          close(port)
          {:error, :locked}

        {:error, text} ->
          close(port)
          {:error, {:lock_failed, String.replace_invalid(text, "")}}
      end
    end
  end

  defp find_perl do
    case System.find_executable("perl") do
      nil ->
        {:error, {:lock_failed, "perl is not on the PATH; Helyx needs it for its file locks"}}

      perl ->
        {:ok, perl}
    end
  end

  defp answer(line, nonce) do
    case String.split(line, " ", parts: 3) do
      [^nonce, "ok"] -> :ok
      [^nonce, "locked"] -> :locked
      [^nonce, "error", reason] -> {:error, "cannot open the lock file: " <> reason}
      _other -> :other
    end
  end

  # data is a closure so secrets do not sit in call frames or stacktraces.
  def write_file(port, path, data) when is_function(data, 0),
    do: command(port, fn -> ["w", field(path), field(data.())] end)

  def remove_file(port, path), do: command(port, fn -> ["r", field(path)] end)

  defp field(text), do: [<<IO.iodata_length(text)::32>>, text]

  defp command(port, frame) do
    if send_bytes(port, frame) do
      with {:error, text} <- read_answer(port, &reply/1),
           do: {:error, String.replace_invalid(text, "")}
    else
      {:error, "the lock has ended"}
    end
  end

  defp reply("done"), do: :ok
  defp reply("fail " <> reason), do: {:error, reason}
  defp reply(_line), do: :other

  defp read_answer(port, parse),
    do: read_answer(port, parse, "", System.monotonic_time(:millisecond) + @reply_ms)

  # Keep reading after :exit_status until port :EXIT so trailing non-EOL bytes are not lost.
  defp read_answer(port, parse, pre, deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      wait when wait > 0 ->
        receive do
          {^port, {:data, {:eol, line}}}
          when byte_size(pre) + byte_size(line) < @max_output_bytes ->
            case parse.(line) do
              :other -> read_answer(port, parse, pre <> line <> "\n", deadline)
              answer -> answer
            end

          {^port, {:data, {:noeol, part}}}
          when byte_size(pre) + byte_size(part) < @max_output_bytes ->
            read_answer(port, parse, pre <> part, deadline)

          {^port, {:data, _over}} ->
            {:error, "perl wrote #{@max_output_bytes} bytes with no answer in them"}

          {^port, {:exit_status, _}} ->
            read_answer(port, parse, pre, deadline)

          {:EXIT, ^port, _reason} ->
            {:error, "perl ended with no answer: " <> pre}
        after
          wait -> no_answer()
        end

      _past ->
        no_answer()
    end
  end

  defp no_answer, do: {:error, "perl gave no answer in #{@reply_ms} ms"}

  def release(nil), do: :ok

  def release(port) do
    if send_bytes(port, fn -> "x" end) do
      receive do
        {^port, {:exit_status, _status}} -> :ok
      after
        @release_ms -> :ok
      end
    end

    close(port)
    :ok
  end

  # Evaluate frame inside rescue so failed writes drop stacktraces containing secrets.
  defp send_bytes(port, frame) do
    Port.command(port, frame.())
  rescue
    ArgumentError -> false
  end

  defp close(port) do
    Port.close(port)
  rescue
    ArgumentError -> false
  end
end
