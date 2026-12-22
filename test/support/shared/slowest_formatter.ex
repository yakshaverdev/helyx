defmodule Helyx.Test.SlowestFormatter do
  @moduledoc false
  # ExUnit formatter that prints the top 10 slowest tests and modules at suite
  # end without forcing `--trace` (`max_cases: 1`, `timeout: :infinity`) as
  # ExUnit's built-in `--slowest` flag does.
  use GenServer

  @limit 10

  @impl true
  def init(_opts), do: {:ok, %{tests: [], modules: %{}}}

  @impl true
  def handle_cast({:test_finished, %ExUnit.Test{state: {:excluded, _}}}, state),
    do: {:noreply, state}

  def handle_cast({:test_finished, %ExUnit.Test{state: {:skipped, _}}}, state),
    do: {:noreply, state}

  def handle_cast(
        {:test_finished, %ExUnit.Test{time: us, name: name, module: mod, tags: tags}},
        state
      ) do
    ms = us / 1_000.0
    file = Map.get(tags, :file, "")
    line = Map.get(tags, :line, 0)
    async? = Map.get(tags, :async, false)

    modules =
      Map.update(state.modules, {mod, file, async?}, {ms, 1}, fn {tot, count} ->
        {tot + ms, count + 1}
      end)

    tests = [{ms, mod, name, file, line, async?} | state.tests]
    {:noreply, %{state | tests: tests, modules: modules}}
  end

  def handle_cast({:suite_finished, _times}, %{tests: []} = state), do: {:noreply, state}

  def handle_cast({:suite_finished, _times}, state) do
    IO.write([format_slowest_tests(state.tests), format_slowest_modules(state.modules)])
    {:noreply, state}
  end

  def handle_cast(_event, state), do: {:noreply, state}

  defp format_slowest_tests(tests) do
    rows =
      tests
      |> Enum.sort_by(fn {ms, _, _, _, _, _} -> -ms end)
      |> Enum.take(@limit)
      |> Enum.map(fn {ms, mod, name, file, line, async?} ->
        mode = if async?, do: "async", else: "sync"
        rel = Path.relative_to_cwd(file)
        "  #{format_ms(ms)} (#{mode}) #{inspect(mod)}: #{name} [#{rel}:#{line}]\n"
      end)

    ["\nTop #{@limit} slowest tests (parallel wall time):\n" | rows]
  end

  defp format_slowest_modules(modules) do
    rows =
      modules
      |> Enum.sort_by(fn {_, {ms, _}} -> -ms end)
      |> Enum.take(@limit)
      |> Enum.map(fn {{mod, file, async?}, {ms, count}} ->
        mode = if async?, do: "async", else: "sync"
        rel = Path.relative_to_cwd(file)
        "  #{format_ms(ms)} (#{count} tests, #{mode}) #{inspect(mod)} [#{rel}]\n"
      end)

    ["\nTop #{@limit} slowest modules (sum of test times):\n" | rows]
  end

  defp format_ms(ms), do: :io_lib.format("~8.1fms", [ms]) |> IO.iodata_to_binary()
end
