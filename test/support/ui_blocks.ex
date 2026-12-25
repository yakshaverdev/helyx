# Test tools of UI blocks (docs/features/ui-blocks.md), for the session
# tests of UI blocks and of the hooks with UI blocks.

defmodule Helyx.Test.UIBlocks.Result do
  @moduledoc false
  # Returns the UI blocks that its "mode" names: "n.<k>", k small blocks;
  # "max" and "big", one block with an integer of 100 or 101 digits; "huge",
  # one block over the byte bound; "error", an error result with one block;
  # "none", an empty list.
  use Helyx.Test.Tool, name: "result", description: "Returns UI blocks."

  def block(i), do: %{"kind" => "progress", "text" => "b#{i}", "i" => i}

  @impl true
  def run(%{"mode" => "n." <> k}, _cwd),
    do: {:ok, "r", Enum.map(1..String.to_integer(k), &block/1)}

  def run(%{"mode" => "max"}, _cwd), do: {:ok, "r", [Map.put(block(1), "n", 10 ** 100 - 1)]}
  def run(%{"mode" => "big"}, _cwd), do: {:ok, "r", [Map.put(block(1), "n", 10 ** 100)]}

  def run(%{"mode" => "huge"}, _cwd),
    do: {:ok, "r", [%{"kind" => "table", "text" => String.duplicate("x", 70_000)}]}

  def run(%{"mode" => "error"}, _cwd), do: {:error, "e", [block(1)]}
  def run(%{"mode" => "none"}, _cwd), do: {:ok, "r", []}
end

defmodule Helyx.Test.UIBlocks.GatedResult do
  @moduledoc false
  # Waits on a gate (`Helyx.Test.Gate`), then returns a text and optional UI block.
  use Helyx.Test.Tool, name: "gated_result", description: "Waits on a gate and returns UI blocks."

  @impl true
  def run(args, _cwd) do
    with %{"gate" => gate} <- args, do: {:ok, "done"} = Helyx.Test.Gate.wait(gate)

    case args do
      %{"result" => text} -> {:ok, "ok", [%{"kind" => "progress", "text" => text}]}
      _none -> {:ok, "ok"}
    end
  end
end

defmodule Helyx.Test.UIBlocks.Background do
  @moduledoc false
  # A background run: takes a place, answers "started", waits for the gate
  # in "gate", then ends with one UI block (which background runs discard).
  use Helyx.Test.Tool, name: "bg_blocks", description: "Runs in the background."

  def block, do: %{"kind" => "progress", "text" => "end"}

  @impl true
  def run(%{"gate" => gate}, _cwd) do
    {:ok, _place} = Helyx.Tool.background()
    :ok = Helyx.Tool.started("started")
    {:ok, "done"} = Helyx.Test.Gate.wait(gate)
    {:ok, "finished", [block()]}
  end
end

defmodule Helyx.Test.UIBlocks.Asker do
  @moduledoc false
  # Asks the clients with the request in "request" (`Helyx.Tool.ask/1`),
  # after the gate in "gate" when it has one, and gives the inspected reply.
  use Helyx.Test.Tool, name: "asker", description: "Asks the clients."

  @impl true
  def run(%{"request" => request} = args, _cwd) do
    with %{"gate" => gate} <- args, do: {:ok, "done"} = Helyx.Test.Gate.wait(gate)
    {:ok, inspect(Helyx.Tool.ask(request))}
  end
end
