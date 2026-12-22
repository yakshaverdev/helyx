defmodule Helyx.ModelInfoTest do
  # `docs/features/usage-and-limits.md`, "`Helyx.ModelInfo`" and "Config".
  use ExUnit.Case, async: true

  alias Helyx.ModelInfo

  @ref "codex/m"
  @prices [input: 2.0, output: 10, cache_read: 0.5, cache_write: 4.0]

  defp lookup(entry, ref \\ @ref), do: ModelInfo.lookup("codex", "openai", "m", %{ref => entry})
  defp counts(fields), do: struct!(Helyx.Usage, fields)
  defp cost(fields, prices), do: ModelInfo.cost(counts(fields), Map.new(prices))
  defp current(ids), do: ids -- MapSet.to_list(ModelInfo.classify_legacy(ids))

  describe "lookup/4" do
    test "resolves valid config and rejects invalid config with the failing path" do
      tier = fn size -> {size, [input: 1, output: 2]} end
      tiers = for size <- 1..8, do: tier.(size * 1_000)

      valid = [
        {"full", lookup(context_window: 475_000, prices: @prices),
         %ModelInfo{context_window: 475_000, prices: Map.new(@prices)}},
        {"empty entry", lookup([]), %ModelInfo{}},
        {"empty map", ModelInfo.lookup("codex", "openai", "m", %{}), %ModelInfo{}},
        {"default env", ModelInfo.lookup("codex", "openai", "m"), %ModelInfo{}},
        {"other ref", lookup([context_window: 0], "codex/other"), %ModelInfo{}},
        {"win min", lookup(context_window: 1), %ModelInfo{context_window: 1}},
        {"win max", lookup(context_window: 1_000_000_000),
         %ModelInfo{context_window: 1_000_000_000}},
        {"no cache", lookup(prices: [input: 1, output: 2]),
         %ModelInfo{prices: %{input: 1, output: 2}}}
      ]

      for {label, actual, expected} <- valid, do: assert(actual == {:ok, expected}, label)

      for key <- [:input, :output, :cache_read, :cache_write], good <- [0, 1_000_000.0] do
        actual = lookup(prices: Keyword.put(@prices, key, good))
        assert match?({:ok, %{prices: %{^key => ^good}}}, actual), "#{key}=#{inspect(good)}"
      end

      assert {:ok, %{prices: %{tiers: kept}}} = lookup(prices: @prices ++ [tiers: tiers])
      assert length(kept) == 8
      assert {:ok, _} = lookup(prices: @prices ++ [tiers: [tier.(1), tier.(1_000_000_000)]])

      invalid =
        for(
          bad <- [nil, 0, 1_000_000_001, 1.0, "1"],
          do:
            {"win #{inspect(bad)}", lookup(context_window: bad), [:models, @ref, :context_window]}
        ) ++
          for(
            key <- [:input, :output, :cache_read, :cache_write],
            bad <- [nil, -0.01, 1_000_000.01, "1"],
            do:
              {"#{key}=#{inspect(bad)}", lookup(prices: Keyword.put(@prices, key, bad)),
               [:models, @ref, :prices, key]}
          ) ++
          for(
            key <- [:input, :output],
            do:
              {"missing #{key}", lookup(prices: Keyword.delete(@prices, key)),
               [:models, @ref, :prices, key]}
          ) ++
          for(
            bad <- [
              tiers ++ [tier.(9_000)],
              [tier.(0)],
              [tier.(1_000_000_001)],
              [{1_000, [input: 1]}],
              [{1_000, [input: 1, output: 2, tiers: []]}],
              [{1_000, [input: -1, output: 2]}],
              [:tier],
              %{}
            ],
            do:
              {"tier #{inspect(bad)}", lookup(prices: @prices ++ [tiers: bad]),
               [:models, @ref, :prices, :tiers]}
          ) ++
          [
            {"unknown entry key", lookup(max_output: 1), [:models, @ref, :max_output]},
            {"unknown price key", lookup(prices: @prices ++ [extra: 1]),
             [:models, @ref, :prices, :extra]},
            {"non-kw prices", lookup(prices: %{input: 1, output: 2}), [:models, @ref, :prices]},
            {"non-kw entry", lookup(%{context_window: 1}), [:models, @ref]},
            {"non-map models", ModelInfo.lookup("codex", "openai", "m", [:x]), [:models]}
          ]

      for {label, actual, path} <- invalid do
        assert actual == {:error, {:bad_config, path}}, label
      end
    end
  end

  describe "cost/2" do
    test "computes per-million token costs, nil on missing price, and largest exceeded tier" do
      for {label, fields, expected} <- [
            {"input", [input: 1_000_000], 2.0},
            {"output", [output: 1_000_000], 10.0},
            {"cache_read", [cache_read: 1_000_000], 0.5},
            {"cache_write", [cache_write: 1_000_000], 4.0},
            {"combined", [input: 1_000, output: 100, cache_read: 2_000, cache_write: 10],
             (2_000 + 1_000 + 1_000 + 40) / 1_000_000}
          ] do
        assert {total, :list} = cost(fields, @prices)
        assert_in_delta total, expected, 1.0e-12, label
      end

      base = [input: 2.0, output: 10.0]
      assert cost([cache_read: 1], base) == nil and cost([cache_write: 1], base) == nil
      assert ModelInfo.cost(counts(input: 1), nil) == nil
      assert {total, :list} = cost([input: 1], base)
      assert_in_delta total, 2.0e-6, 1.0e-15

      tiers = [{200, %{input: 3.0, output: 20.0}}, {100, %{input: 5.0, output: 7.0}}]
      thresholds = [{100, 2.0, 10.0}, {101, 5.0, 7.0}, {200, 5.0, 7.0}, {201, 3.0, 20.0}]

      for ordered <- [tiers, Enum.reverse(tiers)], {prompt, input, output} <- thresholds do
        prices = @prices ++ [tiers: ordered]
        assert {total, :list} = cost([input: prompt, output: 1_000_000], prices)
        assert_in_delta total, prompt * input / 1_000_000 + output, 1.0e-9, "prompt=#{prompt}"
      end

      assert {total, :list} = cost([cache_read: 60, cache_write: 40], @prices ++ [tiers: tiers])
      assert_in_delta total, (60 * 0.5 + 40 * 4.0) / 1_000_000, 1.0e-12

      whole = @prices ++ [tiers: [{10, %{input: 3.0, output: 20.0}}]]
      assert {_total, :list} = cost([input: 1, cache_read: 9], whole)
      assert cost([input: 1, cache_read: 10], whole) == nil
    end
  end

  describe "display_name/2, classify_legacy/1, and listing/3" do
    test "formats known families, fallbacks, prefixes, dates, and catalog overrides" do
      for {id, expected} <- [
            {"claude-opus-5-5", "Claude Opus 5.5"},
            {"claude-3-7-sonnet", "Claude 3.7 Sonnet"},
            {"gpt-6.3-astra-mini", "GPT-6.3-Astra Mini"},
            {"gpt-4o", "GPT-4o"},
            {"gpt-image-2", "GPT Image 2"},
            {"o3-mini", "o3-mini"},
            {"deepseek-v4.1-flash", "DeepSeek V4.1 Flash"},
            {"glm-5.3-flash", "GLM 5.3 Flash"},
            {"llama_3.1_70b-instruct", "Llama 3.1 70B Instruct"},
            {"openai/gpt-4o", "GPT-4o"},
            {"claude-haiku-4-5-20251001", "Claude Haiku 4.5 (2025-10-01)"},
            {"gpt-4o-2024-05-13", "GPT-4o (2024-05-13)"},
            {"anthropic/claude-sonnet-4-20250514", "Claude Sonnet 4 (2025-05-14)"}
          ] do
        assert ModelInfo.display_name(id) == expected, id
      end

      assert ModelInfo.display_name("gpt-4o", "  GPT-4o Omni ") == "GPT-4o Omni"

      for raw <- [nil, "", "  ", "gpt-4o", "openai/gpt-4o"] do
        assert ModelInfo.display_name("openai/gpt-4o", raw) == "GPT-4o", "raw=#{inspect(raw)}"
      end
    end

    test "classifies legacy generations and builds model listings" do
      short = ~w(claude-3-opus claude-3-5-sonnet claude-sonnet-4-5-20250929 claude-opus-5-5)
      sizes = ~w(gpt-oss-20b gpt-oss-120b llama-3.1-8b llama-3.1-70b space-bunny)

      cases = [
        {"empty", [], []},
        {"<=4", short, short},
        {"claude tiers",
         ~w(claude-2 claude-3-7-sonnet claude-opus-4 claude-sonnet-4-5-20250929 claude-opus-5
            claude-fable-5-1 claude-opus-5-5 claude-sonnet-5-5),
         ~w(claude-fable-5-1 claude-opus-5-5 claude-sonnet-5-5)},
        {"claude half-major",
         ~w(claude-3-opus claude-3-5-haiku claude-opus-4 claude-sonnet-4-5 claude-haiku-4-5),
         ~w(claude-sonnet-4-5 claude-haiku-4-5)},
        {"gpt/o-series",
         ~w(gpt-4o gpt-5 gpt-5.4 gpt-6-sol gpt-6.1-sol gpt-6-astra o1 o3 o4-mini gpt-image-2
            text-embedding-3-large),
         ~w(gpt-6.1-sol gpt-6-astra o4-mini gpt-image-2 text-embedding-3-large)},
        {"gpt line", ~w(gpt-4o gpt-4.1 gpt-5 gpt-5-mini gpt-5.4 gpt-5.4-mini),
         ~w(gpt-5.4 gpt-5.4-mini)},
        {"gemini",
         ~w(gemini-1.5-pro gemini-2.0-flash gemini-2.0-flash-lite gemini-2.5-pro gemini-2.5-flash),
         ~w(gemini-2.5-pro gemini-2.5-flash)},
        {"snapshot alias",
         ~w(gpt-4o gpt-4o-2024-05-13 gpt-4o-2024-08-06 gpt-4o-mini gpt-4o-mini-2024-07-18),
         ~w(gpt-4o gpt-4o-mini)},
        {"snapshot latest", ~w(m-a-2024-05-13 m-a-20240806 m-b-20250101 m-c m-d),
         ~w(m-a-20240806 m-b-20250101 m-c m-d)},
        {"sizes/versionless", sizes, sizes}
      ]

      for {label, ids, expected} <- cases, do: assert(current(ids) == expected, label)

      for ids <- [
            ~w(a-1 a-2 a-3 a-4 a-5),
            ~w(x-1-20240101 x-1-20240102 x-1-20240103 x-1-20240104 x-1-20240105)
          ] do
        assert current(ids) != [], inspect(ids)
      end

      ids = ~w(claude-opus-4 claude-opus-5 claude-opus-5-5 claude-fable-5-2)
      models = for id <- ids, do: {id, %ModelInfo{context_window: 200_000}}
      all = models ++ [{"custom-x", %ModelInfo{name: "Custom X"}}]
      listing = ModelInfo.listing(all, :api, {["low", "high"], "high"})

      assert Enum.map(listing, &{&1.id, &1.display_name, &1.legacy}) == [
               {"claude-opus-4", "Claude Opus 4", true},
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
