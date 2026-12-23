defmodule Helyx.Transport.WebSocket.OpsTest do
  use ExUnit.Case, async: true

  # Fresh VM regression (2026-11-11): subscribe_params must not depend on pre-loaded atoms.
  # Uses apply/3 so compiling the script does not load Ops before the premise check.
  @subscribe """
  false =
    try do
      :erlang.binary_to_existing_atom("answers")
      true
    rescue
      _ -> false
    end

  params = %{"session" => "abc", "answers" => true, "tail" => 5}

  {:ok, _session, opts} =
    apply(Helyx.Transport.WebSocket.Ops, :subscribe_params, [Helyx.Core, params])

  {_, true} = Enum.find(opts, fn {key, _} -> Atom.to_string(key) == "answers" end)
  {_, 5} = Enum.find(opts, fn {key, _} -> Atom.to_string(key) == "tail" end)

  IO.puts("ok")
  """

  # Boots a fresh VM (~1s) to verify subscribe option atoms are owned by the transport.
  @tag :slow
  test "the options of a subscribe are atoms that the transport names" do
    paths = Enum.flat_map([:helyx_plugins, :helyx], &["-pa", Application.app_dir(&1, "ebin")])

    {out, status} =
      System.cmd("elixir", paths ++ ["-e", @subscribe], stderr_to_stdout: true)

    assert status == 0, "the VM ended with #{status}:\n#{out}"
    assert out == "ok\n"
  end
end
