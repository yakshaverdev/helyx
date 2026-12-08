defmodule Helyx.ReasonTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  test "formats strings, exceptions, crash tuples, and arbitrary terms within 4000 bytes" do
    message = "Parser could not read the field named Stacktrace:"
    assert Helyx.Reason.text(message) == message
    assert Helyx.Reason.text({:error, message}) == inspect({:error, message})

    error = %RuntimeError{message: "codex: busy"}
    assert Helyx.Reason.text({:provider_init, error}) == "codex: busy"
    assert Helyx.Reason.text({:provider_init, {:task_exit, error}}) == "codex: busy"
    assert Helyx.Reason.text({:provider_error, :turn, error}) == "codex: busy"
    assert Helyx.Reason.text({error, {GenServer, :call, [:s, :req, 5_000]}}) == "codex: busy"

    long = String.duplicate("a", 5_000)
    assert byte_size(Helyx.Reason.text(long)) == 4_000
  end

  test "logs the kind of a term without its payload" do
    for {reason, kind} <- [
          {%RuntimeError{message: "secret"}, "RuntimeError"},
          {:timeout, ":timeout"},
          {{:provider_error, :turn, "secret"}, ":provider_error"},
          {"secret", "term"}
        ] do
      log = capture_log(fn -> Helyx.Reason.log("turn failed", reason) end)
      assert log =~ "turn failed: #{kind}\n"
      refute log =~ "secret"
    end
  end
end
