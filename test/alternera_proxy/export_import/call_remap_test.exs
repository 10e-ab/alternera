defmodule AlterneraProxy.ExportImport.CallRemapTest do
  @moduledoc """
  A `call` step exports the called pipeline's name (`pipeline_name`) next
  to its id, at any depth of a section or On error; an import remaps `pipeline_id`
  to the pipeline it means in the importing tenant: the one the document's
  pipeline with that id landed as, else the tenant's pipeline of that
  name. An id neither finds is kept.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.ExportImport.Importer

  defp call(id), do: %{"plugin" => "call", "settings" => %{"pipeline_id" => id}}

  defp rule(sections) do
    Map.merge(
      %{
        id: "checkout-id",
        name: "checkout",
        description: nil,
        host_pattern: "*",
        priority: 100,
        enabled: true,
        conditions: [],
        before: [],
        implementation: [],
        after: [],
        on_error: [],
        deadline_ms: 10_000,
        labels: %{}
      },
      sections
    )
  end

  test "an exported call names the pipeline it calls, at any depth" do
    nested = %{
      "type" => "try",
      "steps" => [call("tax-id")],
      "catches" => [%{"steps" => [call("audit-id")], "then" => "continue"}]
    }

    exported =
      Exporter.export_pipeline(rule(%{implementation: [call("tax-id")], on_error: [nested]}), %{
        "tax-id" => "tax",
        "audit-id" => "audit"
      })

    assert [%{"configuration" => %{"pipeline_id" => "tax-id", "pipeline_name" => "tax"}}] =
             exported["implementation"]

    [%{"steps" => [inner], "catches" => [%{"steps" => [caught]}]}] = exported["on_error"]
    assert inner["configuration"]["pipeline_name"] == "tax"
    assert caught["configuration"]["pipeline_name"] == "audit"
  end

  test "a call to a pipeline the names do not know exports as it is" do
    exported = Exporter.export_pipeline(rule(%{implementation: [call("gone")]}), %{})

    assert [%{"configuration" => %{"pipeline_id" => "gone"} = settings}] =
             exported["implementation"]

    refute Map.has_key?(settings, "pipeline_name")
  end

  test "an import remaps by the landed id first, then by name, else keeps the id" do
    targets = %{ids: %{"tax-id" => "local-tax"}, names: %{"audit" => "local-audit"}}

    data = %{
      "implementation" => [
        call("tax-id"),
        put_in(call("other-audit-id"), ["settings", "pipeline_name"], "audit"),
        call("unknown")
      ],
      "on_error" => []
    }

    assert %{"implementation" => [a, b, c]} = Importer.remap_calls(data, targets)
    assert a["settings"]["pipeline_id"] == "local-tax"
    assert b["settings"]["pipeline_id"] == "local-audit"
    assert c["settings"]["pipeline_id"] == "unknown"
  end
end
