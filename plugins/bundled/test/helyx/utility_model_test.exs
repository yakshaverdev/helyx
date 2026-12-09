defmodule Helyx.UtilityModelTest do
  use ExUnit.Case, async: true

  alias Helyx.UtilityModel

  # A model provider whose one call never ends, for the timeout.
  defmodule Stuck do
    @moduledoc false
    use Helyx.Provider.Loop

    @impl Helyx.Provider
    def id, do: "stuck"

    @impl Helyx.Provider.Loop
    def stream(_model, _context, _opts),
      do: {:ok, Stream.repeatedly(fn -> Process.sleep(:infinity) end)}
  end

  setup do
    core = :"core_#{System.unique_integer([:positive])}"
    plugins = [Helyx.Provider.Fake, Helyx.Provider.Codex, Stuck]
    start_supervised!({Helyx.Core, name: core, plugins: plugins})
    %{core: core}
  end

  test "one call gives the text of the answer to the system prompt and the prompt", %{core: core} do
    assert UtilityModel.complete(core, "fake/echo", prompt: "a short title") ==
             {:ok, "a short title"}

    assert UtilityModel.complete(core, "fake/system", system: "Be brief.", prompt: "hi") ==
             {:ok, "Be brief."}
  end

  test "a scripted answer joins its text and leaves out its tool calls", %{core: core} do
    call = %Helyx.Message.ToolCall{id: "c1", name: "bash", arguments: %{}}
    :ok = Helyx.Provider.Fake.script(core, "titler", [["Fix ", call, "the build"]])
    assert UtilityModel.complete(core, "fake/titler", prompt: "x") == {:ok, "Fix the build"}
  end

  test "a bad ref, an unknown provider, and a harness give an error", %{core: core} do
    assert UtilityModel.complete(core, "nope", prompt: "x") ==
             {:error, {:invalid_model_ref, "nope"}}

    assert UtilityModel.complete(core, "other/m", prompt: "x") ==
             {:error, {:unknown_provider, "other"}}

    assert UtilityModel.complete(core, "codex/gpt-5", prompt: "x") ==
             {:error, {:unsupported_provider, "codex"}}
  end

  test "an error of the provider and a call past the timeout give an error", %{core: core} do
    assert UtilityModel.complete(core, "fake/unscripted", prompt: "x") ==
             {:error, {:no_script, "unscripted"}}

    assert UtilityModel.complete(core, "stuck/m", prompt: "x", timeout_ms: 50) ==
             {:error, :timeout}
  end
end
