defmodule AlterneraProxy.Pipelines.SharedNamesTest do
  @moduledoc """
  `Pipelines.SharedNames`: the names Throttle and Circuit breaker steps and
  containers share a gate under, found in a pipeline's lists and across a
  tenant's pipelines, as a step editor gets them; and the plugin side,
  `StepAnalysis.shared_names/1`.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.SharedNames
  alias AlterneraProxy.Pipelines.StepAnalysis

  defp throttle(id, name),
    do: %{
      "id" => id,
      "plugin" => "throttle",
      "settings" => %{"max_concurrent" => 1, "name" => name}
    }

  defp breaker(id, name),
    do: %{"id" => id, "plugin" => "circuit_breaker", "settings" => %{"name" => name}}

  test "a step reports its names through its plugin" do
    assert StepAnalysis.shared_names(throttle("t", "erp")) == ["erp"]
    assert StepAnalysis.shared_names(throttle("t", "")) == []

    assert StepAnalysis.shared_names(%{"id" => "x", "plugin" => "throttle", "settings" => %{}}) ==
             []

    assert StepAnalysis.shared_names(%{"id" => "x", "plugin" => "respond", "settings" => %{}}) ==
             []
  end

  test "only plugins with shared_names/1 share names" do
    assert StepAnalysis.shares_names?("throttle")
    assert StepAnalysis.shares_names?("circuit_breaker")
    refute StepAnalysis.shares_names?("respond")
    refute StepAnalysis.shares_names?(nil)
  end

  test "in_lists finds steps and guard containers at any depth, under the step plugin's id" do
    lists = %{
      "before" => [
        throttle("t1", "erp"),
        %{
          "type" => "around",
          "plugin" => "throttle",
          "settings" => %{"name" => "shared"},
          "id" => "g1",
          "steps" => [breaker("b1", "payments")]
        }
      ],
      "on_error" => [
        %{
          "type" => "around",
          "plugin" => "circuit_breaker",
          "settings" => %{"name" => ""},
          "id" => "g2",
          "steps" => []
        }
      ]
    }

    assert SharedNames.in_lists(lists) == [
             {"throttle", "erp"},
             {"throttle", "shared"},
             {"circuit_breaker", "payments"}
           ]
  end

  test "by_plugin names each pipeline once per name" do
    pipelines = [
      %{name: "Orders", before: [throttle("a", "erp"), throttle("b", "erp")]},
      %{name: "Invoices", before: [throttle("c", "erp"), breaker("d", "payments")]}
    ]

    assert SharedNames.by_plugin(pipelines) == %{
             "throttle" => %{"erp" => ["Orders", "Invoices"]},
             "circuit_breaker" => %{"payments" => ["Invoices"]}
           }
  end

  test "for_plugin puts this pipeline first and sorts by name" do
    elsewhere = %{"throttle" => %{"erp" => ["Orders"], "billing" => ["Invoices"]}}

    assert SharedNames.for_plugin(elsewhere, "throttle", [
             {"throttle", "erp"},
             {"circuit_breaker", "x"}
           ]) ==
             [
               %{name: "billing", used_in: ["Invoices"]},
               %{name: "erp", used_in: ["this pipeline", "Orders"]}
             ]

    assert SharedNames.for_plugin(elsewhere, "circuit_breaker") == []
    assert SharedNames.for_plugin(elsewhere, nil) == []
  end
end
