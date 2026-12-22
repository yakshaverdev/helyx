defmodule CodingAgent.Telemetry.RecorderTest do
  # Not async: a telemetry handler is global and the recorder writes a file.
  use ExUnit.Case, async: false

  alias CodingAgent.Telemetry.Recorder

  @moduletag :tmp_dir
  @event [:helyx, :provider, :attempt]
  @max_bytes 4_096
  @meta %{
    provider: "opencode-go",
    model: "kimi-k2",
    attempt: 0,
    status: 429,
    error: nil,
    decision: :wait,
    wait_ms: 1
  }

  defp start do
    name = :"recorder_#{System.unique_integer([:positive])}"
    start_supervised!({Recorder, name: name})
    name
  end

  defp emit(name), do: Recorder.handle_event(@event, %{duration: 1}, @meta, %{server: name})
  defp execute, do: :telemetry.execute(@event, %{duration: 1}, @meta)
  defp lines(path), do: path |> File.read!() |> String.split("\n", trim: true)

  defp per_file do
    div(@max_bytes, IO.iodata_length(Recorder.line(@event, %{duration: 1}, @meta)))
  end

  test "line/3 encodes contract keys, optional duration, and drops unknown metadata" do
    duration = System.convert_time_unit(3, :millisecond, :native)

    line =
      @event
      |> Recorder.line(%{duration: duration}, Map.put(@meta, :prompt, "secret"))
      |> IO.iodata_to_binary()

    assert [single] = String.split(line, "\n", trim: true)
    assert line == single <> "\n"
    json = JSON.decode!(line)
    assert json["ts"] =~ ~r/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z\z/

    assert Map.delete(json, "ts") == %{
             "event" => "helyx.provider.attempt",
             "ms" => 3,
             "provider" => "opencode-go",
             "model" => "kimi-k2",
             "attempt" => 0,
             "status" => 429,
             "error" => nil,
             "decision" => "wait",
             "wait_ms" => 1
           }

    no_ms =
      @event
      |> Recorder.line(%{}, %{@meta | status: nil, wait_ms: nil})
      |> IO.iodata_to_binary()
      |> JSON.decode!()

    assert Map.fetch(no_ms, "status") == {:ok, nil}
    assert Map.fetch(no_ms, "wait_ms") == {:ok, nil}
    refute Map.has_key?(no_ms, "ms")
  end

  test "lifecycle: drops when closed or stopped, records while open, validates open/3",
       %{tmp_dir: dir} do
    name = start()
    path = Path.join(dir, "telemetry.jsonl")
    File.mkdir_p!(folder = Path.join(dir, "folder"))

    assert Recorder.path(name) == nil and emit(name) == :ok and execute() == :ok
    refute File.exists?(path)

    for {label, target, cap, expected} <- [
          {"directory", folder, @max_bytes, {:error, :not_regular}},
          {"relative path", "relative/telemetry.jsonl", @max_bytes, {:error, :einval}},
          {"below min cap", path, @max_bytes - 1, {:error, :einval}},
          {"above max cap", path, 1_073_741_825, {:error, :einval}}
        ] do
      assert Recorder.open(name, target, cap) == expected, label
    end

    assert Recorder.path(name) == nil
    assert Recorder.open(name, path, @max_bytes) == :ok and Recorder.path(name) == path
    for _ <- 1..3, do: execute()

    assert [_, _, _] = recorded = lines(path)
    assert Enum.all?(recorded, &(JSON.decode!(&1)["event"] == "helyx.provider.attempt"))

    assert Recorder.close(name) == :ok and Recorder.path(name) == nil
    size = File.stat!(path).size
    assert emit(name) == :ok and execute() == :ok
    assert File.stat!(path).size == size

    gone = :"gone_#{System.unique_integer([:positive])}"
    refute Process.whereis(gone)
    assert emit(gone) == :ok
  end

  test "rotation caps file size, keeps one backup, and replaces it on next roll",
       %{tmp_dir: dir} do
    name = start()
    path = Path.join(dir, "telemetry.jsonl")
    older = path <> ".0"
    assert Recorder.open(name, path, @max_bytes) == :ok

    n = per_file()
    assert n > 1
    for _ <- 1..(n * 3), do: execute()

    assert File.stat!(path).size <= @max_bytes
    assert File.stat!(older).size <= @max_bytes
    assert [_ | _] = lines(older)
    assert Enum.all?(lines(path) ++ lines(older), &is_map(JSON.decode!(&1)))

    first_inode = File.stat!(older).inode
    for _ <- 1..n, do: execute()

    assert File.stat!(older).inode != first_inode
    assert File.stat!(path).size <= @max_bytes and lines(path) != [] and lines(older) != []
  end

  @tag capture_log: true
  test "rotation failure stops recording at the cap while keeping the handler attached",
       %{tmp_dir: dir} do
    name = start()
    path = Path.join(dir, "telemetry.jsonl")
    File.mkdir_p!(Path.join(path <> ".0", "kept"))
    assert Recorder.open(name, path, @max_bytes) == :ok

    for _ <- 1..(per_file() * 3), do: execute()

    assert File.stat!(path).size <= @max_bytes
    assert Recorder.path(name) == nil
    assert emit(name) == :ok
    assert Enum.any?(:telemetry.list_handlers(@event), &(&1.id == {Recorder, name}))
  end
end
