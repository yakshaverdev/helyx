defmodule CodingAgent.LeaseTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Lease

  @moduletag :tmp_dir
  @dead_pid 999_999_999

  test "acquire, held?, release, and error paths", %{tmp_dir: root} do
    for env <- [%{}, %{"RELEASE_ROOT" => root}, %{"RELEASE_VSN" => "0.1.0+abc1234"}] do
      assert Lease.acquire(env) == {:ok, :none}, inspect(env)
    end

    assert Lease.release(:none) == :ok
    assert File.ls!(root) == []

    env = %{"RELEASE_ROOT" => root, "RELEASE_VSN" => "0.1.0+abc1234"}
    assert {:ok, path} = Lease.acquire(env)
    assert path == Path.join(root, Lease.marker_name())
    assert File.read!(path) == "#{System.pid()} #{Path.basename(root)}\n"
    assert Lease.held?(root)

    assert Lease.release(path) == :ok
    refute File.exists?(path)
    refute Lease.held?(root)

    bad = %{env | "RELEASE_ROOT" => Path.join(root, "missing")}
    assert {:error, text} = Lease.acquire(bad)
    assert text =~ "could not write the build lease"
  end

  test "held?/1 distinguishes live pids from stale and malformed markers", %{tmp_dir: root} do
    markers =
      ~w(.helyx-lease-x .helyx-lease- .helyx-lease-0 .helyx-lease--1) ++
        [Lease.marker_name(@dead_pid)]

    for name <- markers, do: File.write!(Path.join(root, name), "x\n")
    refute Lease.held?(root)

    File.write!(Path.join(root, Lease.marker_name()), "#{System.pid()} x\n")
    assert Lease.held?(root)
  end
end
