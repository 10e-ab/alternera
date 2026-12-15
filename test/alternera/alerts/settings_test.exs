defmodule Alternera.Alerts.SettingsTest do
  @moduledoc """
  What raises alerts, as a tenant sets it: a watched rule's numbers are
  checked and only the ones that differ from Alternera's are kept; a
  system differs or is not watched; who is told and quiet hours are
  checked; own rules are validated; only a tenant admin changes any of it.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Alerts.Settings
  alias Alternera.Landscape.Systems

  setup do
    tenant = create_tenant()
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")
    admin = %{admin | current_tenant_id: tenant.id}
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    %{tenant: tenant, admin: admin, erp: erp}
  end

  defp rule(ctx, id) do
    {:ok, rules} = Settings.rules(ctx.tenant.id, ctx.admin)
    Enum.find(rules, &(&1.id == id))
  end

  test "the rules start with Alternera's numbers; a change keeps only what differs", ctx do
    {:ok, rules} = Settings.rules(ctx.tenant.id, ctx.admin)
    assert length(rules) == 8
    assert %{enabled: true, changed: [], numbers: %{"share" => 20}} = rule(ctx, "failing")

    {:ok, _} =
      Settings.set_rule(ctx.tenant.id, ctx.admin, "failing", %{
        settings: %{"share" => "35", "window" => "5"},
        urgency: :normal
      })

    assert %{numbers: %{"share" => 35, "window" => 5}, changed: ["share"], urgency: :normal} =
             rule(ctx, "failing")

    {:ok, _} = Settings.set_rule(ctx.tenant.id, ctx.admin, "failing", %{reset: true})
    assert %{numbers: %{"share" => 20}, changed: []} = rule(ctx, "failing")
  end

  test "numbers out of range and unknown rules are refused", ctx do
    assert {:error, _} =
             Settings.set_rule(ctx.tenant.id, ctx.admin, "failing", %{
               settings: %{"share" => "250"}
             })

    assert {:error, "There is no rule nope."} =
             Settings.set_rule(ctx.tenant.id, ctx.admin, "nope", %{enabled: false})

    assert {:error, _} =
             Settings.set_rule(ctx.tenant.id, ctx.admin, "failing", %{tell: %{"mail" => "yes"}})
  end

  test "a system differs with its own numbers and a note, or is the same as the rest", ctx do
    {:ok, _} =
      Settings.set_rule_system(ctx.tenant.id, ctx.admin, "slow", ctx.erp.id, %{
        settings: %{"times" => "5"},
        note: "Batch answers are slow on purpose"
      })

    assert %{systems: [%{system_name: "ERP", watched: true, numbers: %{"times" => 5}} = s]} =
             rule(ctx, "slow")

    assert s.note == "Batch answers are slow on purpose"
    assert {:watched, %{"times" => 5}} = Settings.for_system(rule(ctx, "slow"), ctx.erp.id)

    :ok = Settings.drop_rule_system(ctx.tenant.id, ctx.admin, "slow", ctx.erp.id)
    assert %{systems: []} = rule(ctx, "slow")
  end

  test "an own rule is checked before it is kept", ctx do
    base = %{name: "Stock 404s", compare: :more, amount: 3, unit: :calls, window: 10}

    assert {:error, _} =
             Settings.create_own_rule(ctx.tenant.id, ctx.admin, Map.put(base, :answer, :status))

    assert {:error, _} =
             Settings.create_own_rule(
               ctx.tenant.id,
               ctx.admin,
               %{base | unit: :percent, amount: 150} |> Map.put(:answer, :"5xx")
             )

    {:ok, rule} =
      Settings.create_own_rule(
        ctx.tenant.id,
        ctx.admin,
        Map.merge(base, %{answer: :status, status: 404, system_id: ctx.erp.id})
      )

    assert rule.created_by
    {:ok, [listed]} = Settings.own_rules(ctx.tenant.id, ctx.admin)
    assert listed.id == rule.id

    {:ok, updated} = Settings.update_own_rule(rule, ctx.admin, %{enabled: false})
    refute updated.enabled
    assert :ok = Settings.delete_own_rule(updated, ctx.admin)
    assert {:ok, []} = Settings.own_rules(ctx.tenant.id, ctx.admin)
  end

  test "only a tenant admin changes what raises alerts", ctx do
    viewer = create_user(%{})
    create_membership(viewer, ctx.tenant, "log_viewer")
    viewer = %{viewer | current_tenant_id: ctx.tenant.id}

    assert {:ok, _rules} = Settings.rules(ctx.tenant.id, viewer)
    assert {:error, _} = Settings.set_rule(ctx.tenant.id, viewer, "failing", %{enabled: false})

    assert {:error, _} =
             Settings.create_own_rule(ctx.tenant.id, viewer, %{
               name: "x",
               compare: :more,
               amount: 1,
               unit: :calls,
               answer: :any,
               window: 5
             })
  end
end
