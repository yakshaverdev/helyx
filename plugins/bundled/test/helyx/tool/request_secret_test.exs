defmodule Helyx.Tool.RequestSecretTest do
  # The request_secret tool: its argument checks, the secret block of the ask,
  # file and inline delivery, cancel, and a run with no client
  # (docs/features/ui-blocks.md, `secret`).
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]

  alias Helyx.{Message, Session}
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Tool.RequestSecret

  setup do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake, RequestSecret]}, id: core)
    %{core: core}
  end

  defp run(core, arguments, subscribe_opts) do
    model = "s_#{System.unique_integer([:positive])}"
    call = %ToolCall{id: "s1", name: "request_secret", arguments: arguments}
    :ok = Fake.script(core, model, [[call], ["Done."]])
    {:ok, session} = Session.start(core, model: "fake/#{model}")
    {:ok, _snapshot, _ref} = Session.subscribe(session, subscribe_opts)
    :ok = Session.prompt(session, "go")
    session
  end

  defp answer(core, arguments, answer) do
    session = run(core, arguments, answers: true)
    [ask] = of_type(collect_until(:ask), :ask)
    assert Session.answer(session, ask.ask_id, answer) == :ok
    {ask, result(collect_until(:turn_end))}
  end

  defp result(events) do
    [%{message: message}] = of_type(events, :tool_execution_end)
    {message.is_error, Message.text(message)}
  end

  test "bad arguments give an error result before the ask" do
    assert {:error, "label is required"} = RequestSecret.run(%{}, ".")
    assert {:error, _} = RequestSecret.run(%{"label" => ""}, ".")
    assert {:error, _} = RequestSecret.run(%{"label" => String.duplicate("a", 121)}, ".")

    assert {:error, _} =
             RequestSecret.run(%{"label" => "x", "hint" => String.duplicate("a", 501)}, ".")

    assert {:error, _} = RequestSecret.run(%{"label" => "x", "delivery" => "email"}, ".")
  end

  test "file delivery writes a 0600 file and keeps the value out of the result", %{core: core} do
    secret = "sk-very-secret-#{System.unique_integer([:positive])}"

    {ask, {false, text}} =
      answer(core, %{"label" => "API token", "hint" => "From the dashboard"}, %{
        "value" => secret
      })

    assert ask.tool == "request_secret"

    assert ask.request == %{
             "kind" => "secret",
             "text" => "secret: API token",
             "label" => "API token",
             "hint" => "From the dashboard",
             "delivery" => "file"
           }

    assert {:ok, _} = Helyx.UIBlock.check(ask.request)
    refute text =~ secret

    assert [_, path] =
             Regex.run(~r/^Secret written to (.+) \(mode 0600\)\. Remove it after use\.$/, text)

    on_exit(fn -> File.rm(path) end)

    assert File.read!(path) == secret
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
  end

  test "inline delivery returns the value", %{core: core} do
    {ask, result} =
      answer(core, %{"label" => "PIN", "delivery" => "inline"}, %{"value" => "1234"})

    assert ask.request["delivery"] == "inline"
    assert result == {false, "1234"}
  end

  test "a cancel gives an error result", %{core: core} do
    {_ask, result} = answer(core, %{"label" => "PIN"}, %{"cancelled" => true})
    assert result == {true, "request_secret: cancelled by user"}
  end

  test "an answer of another shape gives an error result", %{core: core} do
    {_ask, result} = answer(core, %{"label" => "PIN"}, %{"value" => 1})
    assert result == {true, "request_secret: the answer of the client did not fit the request"}
  end

  test "with no client the tool gives an error result", %{core: core} do
    run(core, %{"label" => "PIN"}, [])
    assert result(collect_until(:turn_end)) == {true, "No user can provide a secret in this run."}
  end
end
