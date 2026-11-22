defmodule AlterneraProxy.Pipelines.UnfilledSettingsTest do
  @moduledoc """
  The save warning for a step that leaves a required configurable setting
  empty with no Configuration step to fill it (`Pipelines.UnfilledSettings`),
  through `Pipelines.Validation` as the editor and the MCP tools reach it.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines.Validation

  @continue %{"id" => "next", "type" => "continue"}
  @upstream %{"id" => "upstream", "type" => "upstream"}

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    {:ok, tenant_id: tenant.id}
  end

  defp limit(extra \\ %{}),
    do:
      Map.merge(
        %{"id" => "limit", "plugin" => "rate_limit", "settings" => %{"key" => "${client_ip}"}},
        extra
      )

  defp config(values),
    do: %{
      "id" => "defaults",
      "plugin" => "configuration",
      "settings" => %{"plugins" => %{"rate_limit" => values}}
    }

  defp validate(t, before) do
    Validation.validate(
      %{
        name: "orders",
        host_pattern: "api.shop.example",
        before: before,
        implementation: [@upstream]
      },
      tenant_id: t
    )
  end

  defp unfilled(result), do: Enum.filter(result.warnings, &(&1 =~ "not_configured"))

  test "a step leaving required settings empty is warned about, one setting each", %{
    tenant_id: t
  } do
    assert [requests, per_seconds] = t |> validate([limit()]) |> unfilled()
    assert requests =~ "Step limit: leaves requests empty"
    assert requests =~ "plugins.rate_limit.requests"
    assert per_seconds =~ "plugins.rate_limit.per_seconds"
  end

  test "a Configuration step of the pipeline that sets them silences it", %{tenant_id: t} do
    assert [] =
             t
             |> validate([config(%{"requests" => 10, "per_seconds" => 60}), limit()])
             |> unfilled()
  end

  # `Runner.Fill` never fills a step from a later Configuration step.
  test "a Configuration step of the pipeline after the step does not count", %{tenant_id: t} do
    assert [_requests, _per_seconds] =
             t
             |> validate([limit(), config(%{"requests" => 10, "per_seconds" => 60})])
             |> unfilled()
  end

  test "a pipeline around it counts, and only for what it sets", %{tenant_id: t} do
    insert_pipeline(%{
      tenant_id: t,
      name: "tenant defaults",
      host_pattern: "*",
      priority: 1,
      before: [config(%{"requests" => 100})],
      implementation: [@continue],
      after: []
    })

    assert [per_seconds] = t |> validate([limit()]) |> unfilled()
    assert per_seconds =~ "plugins.rate_limit.per_seconds"
  end

  test "a disabled step, and a step that sets its own, are not warned about", %{tenant_id: t} do
    assert [] = t |> validate([limit(%{"enabled" => false})]) |> unfilled()

    own =
      limit(%{
        "settings" => %{"key" => "${client_ip}", "requests" => 5, "per_seconds" => 1}
      })

    assert [] = t |> validate([own]) |> unfilled()
  end

  test "a disabled Configuration step fills nothing", %{tenant_id: t} do
    disabled = Map.put(config(%{"requests" => 10, "per_seconds" => 60}), "enabled", false)
    assert [_requests, _per_seconds] = t |> validate([disabled, limit()]) |> unfilled()
  end
end
