defmodule Alternera.Intakes.SubmissionsListTest do
  @moduledoc """
  `Submissions.list/3`'s filters run in the database before its cap, so the
  oldest request is found by search, whose, state, type, system and desired
  date when newer ones fill the cap; `count/3` counts them uncapped.
  """

  use Alternera.DataCase, async: true

  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.Systems
  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user(%{})
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    admin = %{admin | current_tenant_id: tenant.id}
    other = TestHelpers.create_user(%{})
    TestHelpers.create_membership(other, tenant, "test_admin")
    other = %{other | current_tenant_id: tenant.id}

    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, types} = Types.list(tenant.id, admin)
    integration = Enum.find(types, &(&1.default_key == "new_integration"))
    consumer = Enum.find(types, &(&1.default_key == "new_api_consumer"))

    # The oldest: someone else's, another type, naming the ERP, wanted
    # yesterday, submitted. Three newer drafts of the admin's fill a cap of 2.
    oldest = start(tenant, other, integration, "Oldest orders to the warehouse")

    {:ok, oldest} =
      Submissions.save(oldest, other, %{
        systems: [%{"id" => erp.id, "role" => "receives"}],
        answers: %{"desired_date" => Date.to_iso8601(Date.add(Date.utc_today(), -1))}
      })

    {:ok, oldest} =
      oldest
      |> Ash.Changeset.for_update(:plan, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:status, :submitted)
      |> Ash.update(authorize?: false)

    newer = for n <- 1..3, do: start(tenant, admin, consumer, "Newer #{n}")

    %{
      tenant: tenant,
      admin: admin,
      other: other,
      erp: erp,
      oldest: oldest,
      newer: newer,
      integration: integration
    }
  end

  defp start(tenant, actor, type, title) do
    {:ok, request} =
      Ash.create(Alternera.Intakes.Intake, %{intake_type_id: type.id, title: title},
        action: :start,
        actor: actor,
        tenant: tenant.id
      )

    request
  end

  defp ids(ctx, filters) do
    {:ok, requests} = Submissions.list(ctx.tenant.id, ctx.admin, Map.put(filters, :limit, 2))
    Enum.map(requests, & &1.id)
  end

  test "the cap applies after the filters", ctx do
    refute ctx.oldest.id in ids(ctx, %{})
    assert ids(ctx, %{search: "warehouse"}) == [ctx.oldest.id]
    assert ids(ctx, %{intake_type_id: ctx.integration.id}) == [ctx.oldest.id]
    assert ids(ctx, %{system_id: ctx.erp.id}) == [ctx.oldest.id]
    assert ids(ctx, %{status: "submitted"}) == [ctx.oldest.id]
    assert ids(ctx, %{wanted: {"overdue", Date.utc_today()}}) == [ctx.oldest.id]
    assert ids(ctx, %{wanted: {"week", Date.utc_today()}}) == []
    assert length(ids(ctx, %{wanted: {"none", Date.utc_today()}})) == 2

    # Submitted and unassigned: the tenant admin's to pick up and build.
    waiting = %{whose: {:waiting, ctx.admin.id, true, []}, status: "submitted"}
    assert ctx.oldest.id in ids(ctx, waiting)
    assert ids(ctx, %{whose: {:mine, ctx.admin.id, false}, status: "submitted"}) == []
    assert ids(ctx, %{whose: {:mine, ctx.admin.id, true}, status: "submitted"}) == [ctx.oldest.id]
  end

  test "count counts what the filters keep, uncapped", ctx do
    assert {:ok, 4} = Submissions.count(ctx.tenant.id, ctx.admin, %{})
    assert {:ok, 4} = Submissions.count(ctx.tenant.id, ctx.admin, %{status: "open"})

    assert {:ok, 3} =
             Submissions.count(ctx.tenant.id, ctx.admin, %{whose: {:mine, ctx.admin.id, false}})

    assert {:ok, 1} = Submissions.count(ctx.tenant.id, ctx.admin, %{search: "warehouse"})
  end
end
