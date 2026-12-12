defmodule Helyx.ModelInfoTest do
  # `docs/features/usage-and-limits.md`, "`Helyx.ModelInfo`" and "Config".
  use ExUnit.Case, async: true

  alias Helyx.ModelInfo

  @ref "codex/m"
  @prices [input: 2.0, output: 10, cache_read: 0.5, cache_write: 4.0]

  defp lookup(entry, ref \\ @ref), do: ModelInfo.lookup("codex", "openai", "m", %{ref => entry})

  defp counts(fields), do: struct!(Helyx.Usage, fields)

  defp cost(fields, prices), do: ModelInfo.cost(counts(fields), Map.new(prices))

  describe "lookup/4" do
    test "config gives the window and the prices; with no entry there is nothing" do
      assert {:ok, %ModelInfo{context_window: 475_000, prices: prices}} =
               lookup(context_window: 475_000, prices: @prices)

      assert prices == Map.new(@prices)
      assert {:ok, %{context_window: nil, prices: nil}} = lookup([])

      assert {:ok, %{context_window: nil, prices: nil}} =
               ModelInfo.lookup("codex", "openai", "m", %{})

      assert {:ok, %{context_window: nil, prices: nil}} = ModelInfo.lookup("codex", "openai", "m")
    end

    test "the window from 1 to 10^9" do
      assert {:ok, %{context_window: 1}} = lookup(context_window: 1)
      assert {:ok, %{context_window: 1_000_000_000}} = lookup(context_window: 1_000_000_000)

      for bad <- [0, 1_000_000_001, 1.0, "1", nil] do
        assert lookup(context_window: bad) ==
                 {:error, {:bad_config, [:models, @ref, :context_window]}}
      end
    end

    test "each price a number from 0 to 10^6" do
      for key <- [:input, :output, :cache_read, :cache_write] do
        for good <- [0, 0.0, 1_000_000, 1_000_000.0] do
          assert {:ok, %{prices: %{^key => ^good}}} =
                   lookup(prices: Keyword.put(@prices, key, good))
        end

        for bad <- [-1, -0.01, 1_000_000.01, 1_000_001, "1", nil] do
          assert lookup(prices: Keyword.put(@prices, key, bad)) ==
                   {:error, {:bad_config, [:models, @ref, :prices, key]}}
        end
      end
    end

    test "prices need input and output; the cache prices are optional" do
      assert {:ok, %{prices: %{input: 1, output: 2}}} = lookup(prices: [input: 1, output: 2])

      for key <- [:input, :output] do
        assert lookup(prices: Keyword.delete(@prices, key)) ==
                 {:error, {:bad_config, [:models, @ref, :prices, key]}}
      end
    end

    test "tiers: at most 8, each a size from 1 to 10^9 and a whole price set" do
      tier = fn size -> {size, [input: 1, output: 2]} end
      tiers = for size <- 1..8, do: tier.(size * 1000)

      assert {:ok, %{prices: %{tiers: kept}}} = lookup(prices: @prices ++ [tiers: tiers])
      assert length(kept) == 8
      assert {:ok, _} = lookup(prices: @prices ++ [tiers: [tier.(1), tier.(1_000_000_000)]])

      for bad <- [
            tiers ++ [tier.(9000)],
            [tier.(0)],
            [tier.(1_000_000_001)],
            [{1000, [input: 1]}],
            [{1000, [input: 1, output: 2, tiers: []]}],
            [{1000, [input: -1, output: 2]}],
            [:tier],
            %{}
          ] do
        assert lookup(prices: @prices ++ [tiers: bad]) ==
                 {:error, {:bad_config, [:models, @ref, :prices, :tiers]}}
      end
    end

    test "an unknown key, or a value that is not a keyword list, names its place" do
      assert lookup(max_output: 1) == {:error, {:bad_config, [:models, @ref, :max_output]}}

      assert lookup(prices: @prices ++ [extra: 1]) ==
               {:error, {:bad_config, [:models, @ref, :prices, :extra]}}

      assert lookup(prices: %{input: 1, output: 2}) ==
               {:error, {:bad_config, [:models, @ref, :prices]}}

      assert lookup(%{context_window: 1}) == {:error, {:bad_config, [:models, @ref]}}
      assert ModelInfo.lookup("codex", "openai", "m", [:x]) == {:error, {:bad_config, [:models]}}
    end

    test "an entry of another ref is not checked" do
      assert {:ok, %{context_window: nil}} = lookup([context_window: 0], "codex/other")
    end
  end

  describe "cost/2" do
    test "each count times its price, per million tokens" do
      assert {cost, :list} = cost([input: 1_000_000], @prices)
      assert_in_delta cost, 2.0, 1.0e-9
      assert {cost, :list} = cost([output: 1_000_000], @prices)
      assert_in_delta cost, 10.0, 1.0e-9
      assert {cost, :list} = cost([cache_read: 1_000_000], @prices)
      assert_in_delta cost, 0.5, 1.0e-9
      assert {cost, :list} = cost([cache_write: 1_000_000], @prices)
      assert_in_delta cost, 4.0, 1.0e-9

      assert {cost, :list} =
               cost([input: 1000, output: 100, cache_read: 2000, cache_write: 10], @prices)

      assert_in_delta cost, (2000 + 1000 + 1000 + 40) / 1_000_000, 1.0e-12
    end

    test "a count above 0 with no price gives nil; a count of 0 needs no price" do
      prices = [input: 2.0, output: 10.0]
      assert cost([cache_read: 1], prices) == nil
      assert cost([cache_write: 1], prices) == nil
      assert {cost, :list} = cost([input: 1], prices)
      assert_in_delta cost, 2.0e-6, 1.0e-15
      assert ModelInfo.cost(counts(input: 1), nil) == nil
    end

    test "a tier applies when the prompt is over its size; the largest such size wins" do
      tiers = [tiers: [{200, %{input: 3.0, output: 20.0}}, {100, %{input: 5.0, output: 7.0}}]]

      # The prompt is input + cache_read + cache_write; output is not in it.
      # The order of the tiers does not matter.
      for tiers <- [tiers, [tiers: Enum.reverse(tiers[:tiers])]],
          {prompt, input, output} <- [
            {99, 2.0, 10.0},
            {100, 2.0, 10.0},
            {101, 5.0, 7.0},
            {200, 5.0, 7.0},
            {201, 3.0, 20.0}
          ] do
        assert {cost, :list} = cost([input: prompt, output: 1_000_000], @prices ++ tiers)
        assert_in_delta cost, prompt * input / 1_000_000 + output, 1.0e-9
      end

      assert {cost, :list} = cost([cache_read: 60, cache_write: 40], @prices ++ tiers)
      assert_in_delta cost, (60 * 0.5 + 40 * 4.0) / 1_000_000, 1.0e-12
    end

    test "a tier's price set is whole: a price it lacks is not taken from the base set" do
      prices = @prices ++ [tiers: [{10, %{input: 3.0, output: 20.0}}]]
      assert {_cost, :list} = cost([input: 1, cache_read: 9], prices)
      assert cost([input: 1, cache_read: 10], prices) == nil
    end
  end

  describe "display_name/2" do
    test "formats known families from the id" do
      for {id, name} <- [
            {"claude-fable-5-2", "Claude Fable 5.2"},
            {"claude-opus-5-5", "Claude Opus 5.5"},
            {"claude-sonnet-5-5", "Claude Sonnet 5.5"},
            {"claude-haiku-5-5", "Claude Haiku 5.5"},
            {"claude-3-7-sonnet", "Claude 3.7 Sonnet"},
            {"claude-sonnet-4-5", "Claude Sonnet 4.5"},
            {"gpt-6.3-astra", "GPT-6.3-Astra"},
            {"gpt-6.2-sol", "GPT-6.2-Sol"},
            {"gpt-5.4", "GPT-5.4"},
            {"gpt-4.1-mini", "GPT-4.1 Mini"},
            {"gpt-4o", "GPT-4o"},
            {"gpt-6.3-astra-mini", "GPT-6.3-Astra Mini"},
            {"gpt-image-2", "GPT Image 2"},
            {"o1", "o1"},
            {"o3-mini", "o3-mini"},
            {"o4-mini", "o4-mini"},
            {"gemini-4-neon", "Gemini 4 Neon"},
            {"gemini-2.5-pro", "Gemini 2.5 Pro"},
            {"deepseek-v4-pro", "DeepSeek V4 Pro"},
            {"deepseek-v4.1-flash", "DeepSeek V4.1 Flash"}
          ] do
        assert ModelInfo.display_name(id) == name, id
      end
    end

    test "falls back to title case words, keeps versions, and upcases sizes" do
      assert ModelInfo.display_name("qwen3.6-plus") == "Qwen3.6 Plus"
      assert ModelInfo.display_name("kimi-k2.7-code") == "Kimi K2.7 Code"
      assert ModelInfo.display_name("glm-5.3-flash") == "GLM 5.3 Flash"
      assert ModelInfo.display_name("llama_3.1_70b-instruct") == "Llama 3.1 70B Instruct"
      assert ModelInfo.display_name("space-bunny") == "Space Bunny"
    end

    test "drops a provider prefix and puts a date snapshot in parentheses" do
      assert ModelInfo.display_name("openai/gpt-4o") == "GPT-4o"

      assert ModelInfo.display_name("claude-haiku-4-5-20251001") ==
               "Claude Haiku 4.5 (2025-10-01)"

      assert ModelInfo.display_name("gpt-4o-2024-05-13") == "GPT-4o (2024-05-13)"

      assert ModelInfo.display_name("anthropic/claude-sonnet-4-20250514") ==
               "Claude Sonnet 4 (2025-05-14)"
    end

    test "the catalog name wins unless it is empty or the raw id" do
      assert ModelInfo.display_name("gpt-4o", "GPT-4o Omni") == "GPT-4o Omni"
      assert ModelInfo.display_name("gpt-4o", "  GPT-4o Omni ") == "GPT-4o Omni"

      for raw <- [nil, "", "  ", "gpt-4o", "openai/gpt-4o"] do
        assert ModelInfo.display_name("openai/gpt-4o", raw) == "GPT-4o"
      end
    end
  end

  describe "classify_legacy/1" do
    defp current(ids), do: ids -- MapSet.to_list(ModelInfo.classify_legacy(ids))

    test "4 models or fewer: none is legacy" do
      ids = ~w(claude-3-opus claude-3-5-sonnet claude-sonnet-4-5-20250929 claude-opus-5-5)
      assert ModelInfo.classify_legacy(ids) == MapSet.new()
      assert ModelInfo.classify_legacy([]) == MapSet.new()
    end

    test "Claude: older majors, older half versions, and older versions of a tier" do
      ids =
        ~w(claude-2 claude-3-opus claude-3-5-sonnet claude-3-7-sonnet claude-opus-4
           claude-sonnet-4-5 claude-sonnet-4-5-20250929 claude-opus-5 claude-fable-5-1
           claude-opus-5-5 claude-sonnet-5-5 claude-haiku-5-5)

      assert current(ids) ==
               ~w(claude-fable-5-1 claude-opus-5-5 claude-sonnet-5-5 claude-haiku-5-5)

      # Claude 4.0 trails Claude 4.5 by half a major version, across tiers.
      ids = ~w(claude-3-opus claude-3-5-haiku claude-opus-4 claude-sonnet-4-5 claude-haiku-4-5)
      assert current(ids) == ~w(claude-sonnet-4-5 claude-haiku-4-5)
    end

    test "GPT: older majors and lines; the o series and other families stand alone" do
      ids =
        ~w(gpt-3.5-turbo gpt-4 gpt-4o gpt-4o-mini gpt-4.1 gpt-4.1-mini gpt-5 gpt-5-mini gpt-5.4
           gpt-5.4-mini gpt-6-sol gpt-6.1-sol gpt-6-astra o1 o3 o4-mini gpt-image-2
           text-embedding-3-large)

      assert current(ids) ==
               ~w(gpt-6.1-sol gpt-6-astra o4-mini gpt-image-2 text-embedding-3-large)

      # With GPT-5.4 newest: GPT-5 trails it in the same line.
      ids = ~w(gpt-4o gpt-4.1 gpt-5 gpt-5-mini gpt-5.4 gpt-5.4-mini)
      assert current(ids) == ~w(gpt-5.4 gpt-5.4-mini)
    end

    test "Gemini 1.5 and 2.0 when Gemini 2.5 or newer is present" do
      ids = ~w(gemini-1.5-pro gemini-1.5-flash gemini-2.0-flash gemini-2.0-flash-lite
               gemini-2.5-pro gemini-2.5-flash)

      assert current(ids) == ~w(gemini-2.5-pro gemini-2.5-flash)
    end

    test "a date snapshot is legacy next to its alias or a later snapshot, else current" do
      ids = ~w(gpt-4o gpt-4o-2024-05-13 gpt-4o-2024-08-06 gpt-4o-mini gpt-4o-mini-2024-07-18)
      assert current(ids) == ~w(gpt-4o gpt-4o-mini)

      ids = ~w(m-a-2024-05-13 m-a-20240806 m-b-20250101 m-c m-d)
      assert current(ids) == ~w(m-a-20240806 m-b-20250101 m-c m-d)
    end

    test "sizes are not versions; ids with no version are never legacy" do
      ids = ~w(gpt-oss-20b gpt-oss-120b llama-3.1-8b llama-3.1-70b space-bunny space-bunny-free)
      assert current(ids) == ids
    end

    test "never marks every model legacy" do
      for ids <- [
            ~w(a-1 a-2 a-3 a-4 a-5),
            ~w(x-1-20240101 x-1-20240102 x-1-20240103 x-1-20240104 x-1-20240105)
          ] do
        assert current(ids) != []
      end
    end
  end

  describe "listing/3" do
    test "each entry has a human display name and a legacy flag" do
      models =
        for id <- ~w(claude-opus-4 claude-opus-4-5 claude-opus-5 claude-opus-5-5 claude-fable-5-2),
            do: {id, %ModelInfo{context_window: 200_000}}

      models = models ++ [{"custom-x", %ModelInfo{name: "Custom X"}}]
      listing = ModelInfo.listing(models, :api, {["low", "high"], "high"})

      assert Enum.map(listing, &{&1.id, &1.display_name, &1.legacy}) == [
               {"claude-opus-4", "Claude Opus 4", true},
               {"claude-opus-4-5", "Claude Opus 4.5", true},
               {"claude-opus-5", "Claude Opus 5", true},
               {"claude-opus-5-5", "Claude Opus 5.5", false},
               {"claude-fable-5-2", "Claude Fable 5.2", false},
               {"custom-x", "Custom X", false}
             ]

      assert %{billing: :api, effort_levels: ["low", "high"], default_effort: "high"} =
               hd(listing)
    end
  end
end
