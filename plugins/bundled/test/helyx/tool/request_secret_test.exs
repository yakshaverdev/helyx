defmodule Helyx.Tool.RequestSecretTest do
  # The request_secret tool: argument checks, secret ask block, file and inline
  # delivery, cancel, malformed answers, and no-client error (docs/features/ui-blocks.md).
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]

  alias Helyx.{Message, Session, Sessions}
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Tool.RequestSecret

  defp ask_secret(core, arguments, response \\ :no_client) do
    model = "s_#{System.unique_integer([:positive])}"
    call = %ToolCall{id: "s1", name: "request_secret", arguments: arguments}
    :ok = Fake.script(core, model, [[call], ["Done."]])
    {:ok, session} = Session.start(core, model: "fake/#{model}")
    opts = if response == :no_client, do: [], else: [answers: true]
    {:ok, _snapshot, ref} = Session.subscribe(session, opts)
    :ok = Session.prompt(session, "go")

    ask =
      if response != :no_client do
        [ask] = of_type(collect_until(:ask), :ask)
        assert Session.answer(session, ask.ask_id, response) == :ok
        ask
      end

    [%{message: message}] = of_type(collect_until(:turn_end), :tool_execution_end)
    Process.demonitor(ref, [:flush])
    :ok = Sessions.stop(session)
    {ask, {message.is_error, Message.text(message)}}
  end

  test "rejects invalid arguments before asking" do
    assert {:error, "label is required"} = RequestSecret.run(%{}, ".")

    for bad <- [
          %{"label" => ""},
          %{"label" => String.duplicate("a", 121)},
          %{"label" => "x", "hint" => String.duplicate("a", 501)},
          %{"label" => "x", "delivery" => "email"}
        ] do
      assert {:error, _} = RequestSecret.run(bad, ".")
    end
  end

  test "delivers via 0600 file with redaction, inline, cancel, bad answer, and no client" do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake, RequestSecret]}, id: core)

    # File delivery writes a 0600 temp file and keeps the secret value out of the tool result.
    secret = "sk-very-secret-#{System.unique_integer([:positive])}"
    args = %{"label" => "API token", "hint" => "From the dashboard"}
    {ask, {false, text}} = ask_secret(core, args, %{"value" => secret})

    assert ask.tool == "request_secret"
    assert {:ok, _} = Helyx.UIBlock.check(ask.request)
    req_meta = %{"kind" => "secret", "text" => "secret: API token", "delivery" => "file"}
    assert ask.request == Map.merge(args, req_meta)
    refute text =~ secret

    assert [_, path] =
             Regex.run(~r/^Secret written to (.+) \(mode 0600\)\. Remove it after use\.$/, text)

    on_exit(fn -> File.rm(path) end)
    assert File.read!(path) == secret
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600

    pin = %{"label" => "PIN"}
    inline = Map.put(pin, "delivery", "inline")

    for {req, resp, delivery, expected} <- [
          {inline, %{"value" => "1234"}, "inline", {false, "1234"}},
          {pin, %{"cancelled" => true}, "file", {true, "request_secret: cancelled by user"}},
          {pin, %{"value" => 1}, "file",
           {true, "request_secret: the answer of the client did not fit the request"}}
        ] do
      {ask, res} = ask_secret(core, req, resp)
      assert ask.request["delivery"] == delivery
      assert res == expected
    end

    assert {nil, {true, "No user can provide a secret in this run."}} = ask_secret(core, pin)
  end
end
