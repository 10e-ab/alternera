defmodule Alternera.Mcp.PeopleToolsTest do
  @moduledoc """
  The people MCP tools (plan 072 phase 2): the same answers and access
  rules as the People pages.
  """

  use Alternera.DataCase, async: true

  alias Alternera.Landscape.Systems
  alias Alternera.Mcp.PeopleTools
  alias Alternera.Mcp.SystemTools
  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)
    {:ok, _erp} = Systems.create(tenant.id, actor, %{key: "erp", name: "ERP"})
    {:ok, tenant: tenant, actor: actor}
  end

  defp run(action, args, ctx, actor \\ nil), do: run_on(PeopleTools, action, args, ctx, actor)

  defp run_on(resource, action, args, ctx, actor \\ nil) do
    resource
    |> Ash.ActionInput.for_action(action, args, actor: actor || ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  test "a person is created, given a part, listed, read, changed and deleted", ctx do
    assert {:ok, %{id: id, name: "Sam Cole", access: :none, parts: []}} =
             run(:create_person, %{name: "Sam Cole", title: "Head of finance"}, ctx)

    assert {:ok, %{parts: [%{system: "erp", part: :decides}]}} =
             run(:set_person_part, %{person: "Sam Cole", system: "erp", part: "decides"}, ctx)

    assert {:ok, %{people: [%{person: "Sam Cole", part: :decides}]}} =
             run_on(SystemTools, :get_system, %{system: "erp"}, ctx)

    assert {:ok, %{count: 1, people: [%{id: ^id}]}} = run(:list_people, %{}, ctx)

    assert {:ok, %{title: nil, hours: "9-17"}} =
             run(:update_person, %{person: id, title: "", hours: "9-17"}, ctx)

    assert {:ok, %{parts: []}} =
             run(:set_person_part, %{person: id, system: "erp", part: "none"}, ctx)

    assert {:ok, %{deleted: true}} = run(:delete_person, %{person: "Sam Cole"}, ctx)
    assert {:error, error} = run(:get_person, %{person: "Sam Cole"}, ctx)
    assert Exception.message(error) =~ "Person not found"
  end

  test "an unknown part or system is said", ctx do
    {:ok, _} = run(:create_person, %{name: "Sam"}, ctx)

    assert {:error, error} =
             run(:set_person_part, %{person: "Sam", system: "erp", part: "owns"}, ctx)

    assert Exception.message(error) =~ "Unknown part"

    assert {:error, error} =
             run(:set_person_part, %{person: "Sam", system: "nope", part: "decides"}, ctx)

    assert Exception.message(error) =~ "System not found"
  end

  test "a log viewer reads and cannot write", ctx do
    {:ok, _} = run(:create_person, %{name: "Sam"}, ctx)
    viewer = TestHelpers.member_with_key(ctx.tenant, :log_viewer)

    assert {:ok, %{count: 1}} = run(:list_people, %{}, ctx, viewer)
    assert {:error, %Ash.Error.Forbidden{}} = run(:create_person, %{name: "Mia"}, ctx, viewer)
    assert {:error, %Ash.Error.Forbidden{}} = run(:delete_person, %{person: "Sam"}, ctx, viewer)

    assert {:error, %Ash.Error.Forbidden{}} =
             run(:set_person_part, %{person: "Sam", system: "erp", part: "decides"}, ctx, viewer)
  end

  # A part in a system is the system's record, a developer's to write; the
  # person stays the tenant admin's.
  test "a developer sets a part and cannot write a person", ctx do
    {:ok, _} = run(:create_person, %{name: "Sam"}, ctx)
    developer = TestHelpers.member_with_key(ctx.tenant, :developer)

    assert {:ok, %{parts: [%{system: "erp", part: :decides}]}} =
             run(
               :set_person_part,
               %{person: "Sam", system: "erp", part: "decides"},
               ctx,
               developer
             )

    assert {:error, %Ash.Error.Forbidden{}} = run(:create_person, %{name: "Mia"}, ctx, developer)

    assert {:error, %Ash.Error.Forbidden{}} =
             run(:update_person, %{person: "Sam", title: "Lead"}, ctx, developer)

    assert {:error, %Ash.Error.Forbidden{}} =
             run(:delete_person, %{person: "Sam"}, ctx, developer)
  end
end
