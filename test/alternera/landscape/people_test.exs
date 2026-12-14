defmodule Alternera.Landscape.PeopleTest do
  @moduledoc """
  People and their parts in systems (plan 072 phase 2): one decider per
  system, one part per person and system, the parts going with a deleted
  person or system, access by membership, and writes refused to members.
  """

  use Alternera.DataCase, async: true

  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    admin = member(tenant, "tenant_admin")
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"}, [])
    {:ok, tenant: tenant, admin: admin, erp: erp}
  end

  defp member(tenant, role) do
    user = TestHelpers.create_user(%{})
    TestHelpers.create_membership(user, tenant, role)
    %{user | current_tenant_id: tenant.id}
  end

  defp person!(ctx, name, attrs \\ %{}) do
    {:ok, person} = People.create(ctx.tenant.id, ctx.admin, Map.put(attrs, :name, name))
    person
  end

  test "a person is created, found by id or name, changed and deleted", ctx do
    sam = person!(ctx, "Sam Cole", %{title: "Head of finance"})

    assert {:ok, %{id: id}} = People.get(ctx.tenant.id, ctx.admin, "Sam Cole")
    assert id == sam.id
    assert {:ok, %{name: "Sam Cole"}} = People.get(ctx.tenant.id, ctx.admin, sam.id)
    assert {:ok, nil} = People.get(ctx.tenant.id, ctx.admin, "Nobody")

    assert {:ok, %{hours: "9-17"}} = People.update(sam, ctx.admin, %{hours: "9-17"})
    assert :ok = People.delete(sam, ctx.admin)
    assert {:ok, []} = People.list(ctx.tenant.id, ctx.admin)
  end

  test "a name is unique in the tenant", ctx do
    person!(ctx, "Sam Cole")
    assert {:error, _} = People.create(ctx.tenant.id, ctx.admin, %{name: "Sam Cole"})
  end

  test "one person decides about a system; parts change and go", ctx do
    sam = person!(ctx, "Sam Cole")
    mia = person!(ctx, "Mia Ross")

    assert {:ok, _} = People.set_part(sam, ctx.erp, ctx.admin, :decides)
    assert {:error, _} = People.set_part(mia, ctx.erp, ctx.admin, :decides)
    assert {:ok, _} = People.set_part(mia, ctx.erp, ctx.admin, :looks_after)

    assert {:ok, deciders} = People.deciders(ctx.tenant.id, ctx.admin)
    assert deciders[ctx.erp.id].id == sam.id

    # Changing the part keeps one role per person and system.
    assert {:ok, _} = People.set_part(sam, ctx.erp, ctx.admin, :is_told)
    assert {:ok, roles} = People.roles_of(ctx.erp, ctx.admin)
    assert [{"Mia Ross", :looks_after}, {"Sam Cole", :is_told}] = parts(roles)

    assert {:ok, nil} = People.set_part(sam, ctx.erp, ctx.admin, nil)
    assert {:ok, [%{part: :looks_after}]} = People.roles_of(ctx.erp, ctx.admin)
  end

  test "deleting a system or a person takes their parts with it", ctx do
    sam = person!(ctx, "Sam Cole")
    {:ok, _} = People.set_part(sam, ctx.erp, ctx.admin, :decides)

    assert :ok = Systems.delete(ctx.erp, ctx.admin)
    assert {:ok, [%{roles: []}]} = People.list(ctx.tenant.id, ctx.admin)

    {:ok, billing} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "billing", name: "B"}, [])
    {:ok, _} = People.set_part(sam, billing, ctx.admin, :decides)
    assert :ok = People.delete(sam, ctx.admin)
    mia = person!(ctx, "Mia Ross")
    assert {:ok, _} = People.set_part(mia, billing, ctx.admin, :decides)
  end

  test "access follows the linked login's membership", ctx do
    viewer = member(ctx.tenant, "log_viewer")
    admin_person = person!(ctx, "Admin", %{user_id: ctx.admin.id})
    viewer_person = person!(ctx, "Viewer", %{user_id: viewer.id})
    outsider = person!(ctx, "Supplier desk", %{outside: true})

    access = People.access(ctx.tenant.id, [admin_person, viewer_person, outsider])

    assert access[admin_person.id] == :admin
    assert access[viewer_person.id] == :member
    assert access[outsider.id] == :none
  end

  test "a member reads people and cannot write them", ctx do
    sam = person!(ctx, "Sam Cole")
    viewer = member(ctx.tenant, "log_viewer")

    assert {:ok, [_]} = People.list(ctx.tenant.id, viewer)
    assert {:error, _} = People.create(ctx.tenant.id, viewer, %{name: "Mia"})
    assert {:error, _} = People.update(sam, viewer, %{title: "x"})
    assert {:error, _} = People.set_part(sam, ctx.erp, viewer, :decides)
  end

  defp parts(roles), do: Enum.map(roles, &{&1.person.name, &1.part})
end
