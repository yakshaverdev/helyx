defmodule CodingAgent.Ledger.ReportTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Ledger
  alias CodingAgent.Ledger.Report
  alias Helyx.Session.Totals

  test "text/1 formats all cost variants and cleans control and invalid bytes" do
    for {label, totals, expected} <- [
          {"empty", %Totals{}, ~r/cost\s+-/},
          {"unknown", %Totals{unknown: true}, "$?"},
          {"sub-cent list", %Totals{cost: 0.0042, unknown: true, list: true}, "≥$0.0042 list"},
          {"known", %Totals{cost: 12.34}, "$12.34"}
        ] do
      assert Report.text(%Ledger{totals: totals}) =~ expected, label
    end

    text = Report.text(%Ledger{by_project: %{("\e[31mred" <> <<255>>) => %Totals{input: 1}}})
    refute text =~ "\e"
    assert text =~ "?[31mred?"
  end

  test "json/1 encodes totals, percentiles, hooks, denies, and compactions" do
    t = %Totals{input: 10, output: 5, cache_read: 2, cache_write: 1, cost: 1.23, list: true}

    ledger = %Ledger{
      since: ~U[2026-11-01 00:00:00Z],
      until: ~U[2026-11-04 00:00:00Z],
      totals: t,
      by_day: %{"2026-11-01" => %Totals{input: 10}},
      replies: %{"m" => %{"end_turn" => 1}},
      tools: %{"bash" => %{calls: 1, errors: 0, buckets: %{11 => 1}, max: 1_500}},
      hooks: %{{"before_tool", "deny"} => 1},
      denies: %{"bash" => 1},
      compactions: 2
    }

    assert %{
             "compactions" => 2,
             "denies" => %{"bash" => 1},
             "hooks" => [%{"point" => "before_tool", "answer" => "deny", "count" => 1}],
             "tools" => %{"bash" => %{"p50" => 2_048, "max" => 1_500}},
             "totals" => %{
               "input" => 10,
               "output" => 5,
               "tokens_in" => 13,
               "cache_share" => 15,
               "cost" => 1.23,
               "cost_list" => true,
               "cost_unknown" => false
             }
           } = JSON.decode!(Report.json(ledger))
  end
end
