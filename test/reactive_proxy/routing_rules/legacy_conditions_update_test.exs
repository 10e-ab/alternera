defmodule ReactiveProxy.RoutingRules.LegacyConditionsUpdateTest do
  @moduledoc """
  `ValidateConditions` and `ValidateTransformations` read the changeset with
  `get_attribute/2`, which falls back to the STORED value — so once they were
  added to the primary update action, every update re-validated conditions the
  rule was already carrying. A rule holding something a later rule refuses
  (`case_sensitive`, a retired body transformation) could then never be
  disabled, renamed or re-prioritised, because the refusal had nothing to do
  with the change being made.
  """
  use ReactiveProxy.DataCase, async: true

  import Ecto.Query

  alias ReactiveProxy.Repo
  alias ReactiveProxy.RoutingRules.RoutingRule

  setup do
    tenant = ReactiveProxy.TestHelpers.create_tenant()

    rule =
      RoutingRule
      |> Ash.Changeset.for_create(
        :create,
        %{tenant_id: tenant.id, name: "Legacy", host_pattern: "api.example.com"},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    # Written by a build that accepted these; nothing migrates them.
    from(r in "routing_rules", where: r.id == type(^rule.id, :binary_id))
    |> Repo.update_all(
      set: [
        conditions: [
          %{"type" => "path", "operator" => "equals", "value" => "/x", "case_sensitive" => true}
        ],
        request_transformations: [%{"type" => "body", "action" => "replace", "value" => "x"}]
      ]
    )

    {:ok, tenant_id: tenant.id, rule: Ash.reload!(rule, authorize?: false, tenant: tenant.id)}
  end

  test "a rule carrying legacy conditions can still be disabled", %{
    tenant_id: tenant_id,
    rule: rule
  } do
    assert {:ok, updated} =
             rule
             |> Ash.Changeset.for_update(:update, %{enabled: false},
               authorize?: false,
               tenant: tenant_id
             )
             |> Ash.update(tenant: tenant_id)

    refute updated.enabled
    # The stored conditions are untouched, not silently rewritten.
    assert [%{"case_sensitive" => true}] = updated.conditions
  end

  test "a rule carrying a legacy transformation can still be renamed", %{
    tenant_id: tenant_id,
    rule: rule
  } do
    assert {:ok, updated} =
             rule
             |> Ash.Changeset.for_update(:update, %{name: "Renamed"},
               authorize?: false,
               tenant: tenant_id
             )
             |> Ash.update(tenant: tenant_id)

    assert updated.name == "Renamed"
  end

  test "a method condition naming several methods can be written again", %{
    tenant_id: tenant_id,
    rule: rule
  } do
    # The rule editor re-sends every condition on save, so a condition the
    # matchers accept has to validate too, or renaming the rule fails.
    conditions = [%{"type" => "method", "operator" => "equals", "value" => ["GET", "POST"]}]

    assert {:ok, updated} =
             rule
             |> Ash.Changeset.for_update(:update, %{name: "Two methods", conditions: conditions},
               authorize?: false,
               tenant: tenant_id
             )
             |> Ash.update(tenant: tenant_id)

    assert updated.conditions == conditions
  end

  test "writing those conditions again is still refused", %{tenant_id: tenant_id, rule: rule} do
    assert {:error, %Ash.Error.Invalid{} = error} =
             rule
             |> Ash.Changeset.for_update(
               :update,
               %{conditions: [%{"type" => "path", "value" => "/y", "case_sensitive" => true}]},
               authorize?: false,
               tenant: tenant_id
             )
             |> Ash.update(tenant: tenant_id)

    assert Enum.any?(error.errors, &(&1.field == :conditions))
  end
end
