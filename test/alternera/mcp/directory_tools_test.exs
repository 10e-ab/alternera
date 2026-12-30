defmodule Alternera.Mcp.DirectoryToolsTest do
  @moduledoc """
  Every role may list the tenant's members and clients; addresses, roles and
  a client's settings are for the roles that manage them
  (`Accounts.MemberName`, `Mcp.AdminTools`).
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Accounts.MemberName
  alias Alternera.Intakes.Submissions
  alias Alternera.Mcp.{AdminTools, WorkTools}

  setup do
    tenant = create_tenant()

    named =
      create_user(%{
        name: "Dana Field",
        email: "dana-#{System.unique_integer([:positive])}@a.test"
      })

    create_membership(named, tenant, "developer")
    nameless = create_user(%{})
    create_membership(nameless, tenant, "tenant_admin")
    gone = create_user(%{name: "Gone Member"})

    gone
    |> create_membership(tenant, "log_viewer")
    |> Ash.Changeset.for_update(:update, %{disabled: true})
    |> Ash.update!(authorize?: false, tenant: tenant.id)

    keys = Map.new([:tenant_admin, :developer, :log_viewer], &{&1, member_with_key(tenant, &1)})
    %{tenant: tenant, named: named, nameless: nameless, keys: keys}
  end

  defp run(resource, action, args, tenant, actor) do
    resource
    |> Ash.ActionInput.for_action(action, args, tenant: tenant.id, actor: actor)
    |> Ash.run_action()
  end

  test "members: names for everyone, the rest for a tenant admin", ctx do
    assert {:ok, %{members: all}} =
             run(AdminTools, :list_tenant_members, %{}, ctx.tenant, ctx.keys.tenant_admin)

    assert %{user_email: email, role: "developer"} = Enum.find(all, &(&1.user_id == ctx.named.id))
    assert to_string(email) == to_string(ctx.named.email)
    assert Enum.any?(all, & &1.disabled)

    for role <- [:developer, :log_viewer] do
      assert {:ok, %{members: members} = answer} =
               run(AdminTools, :list_tenant_members, %{}, ctx.tenant, ctx.keys[role])

      assert Enum.all?(members, &(Enum.sort(Map.keys(&1)) == [:user_id, :user_name]))
      names = Enum.map(members, & &1.user_name)
      assert "Dana Field" in names
      refute "Gone Member" in names
      refute inspect(answer) =~ "@"
    end
  end

  test "clients: a log viewer gets the names, a developer the settings", ctx do
    client = create_client(ctx.tenant, %{display_name: "Billing"})

    assert {:ok, %{clients: clients}} =
             run(AdminTools, :list_clients, %{}, ctx.tenant, ctx.keys.log_viewer)

    assert %{id: client.id, display_name: "Billing", active: true} in clients
    assert Enum.all?(clients, &(Enum.sort(Map.keys(&1)) == [:active, :display_name, :id]))

    for role <- [:developer, :tenant_admin] do
      assert {:ok, %{clients: clients}} =
               run(AdminTools, :list_clients, %{}, ctx.tenant, ctx.keys[role])

      assert %{allowed_networks: _, token_scopes: _} = Enum.find(clients, &(&1.id == client.id))
    end
  end

  test "a member without a name is never shown by address, but to a tenant admin", ctx do
    label = MemberName.shown(ctx.nameless)
    assert label == "Member " <> String.slice(ctx.nameless.id, -4, 4)
    assert Submissions.user_name(ctx.nameless) == label

    find = fn viewer ->
      Enum.find(Submissions.members(ctx.tenant.id, viewer), &(&1.id == ctx.nameless.id)).name
    end

    assert find.(ctx.keys.tenant_admin) == to_string(ctx.nameless.email)
    assert find.(ctx.keys.developer) == label
    assert find.(ctx.keys.log_viewer) == label
    assert find.(nil) == label
  end

  test "a task goes to a member by address only for a tenant admin", ctx do
    add = fn who, assignee ->
      run(WorkTools, :add_task, %{title: "Look", assignee: assignee}, ctx.tenant, ctx.keys[who])
    end

    assert {:ok, _task} = add.(:tenant_admin, to_string(ctx.named.email))
    assert {:ok, _task} = add.(:log_viewer, "dana field")

    # The same answer as for an address that is nobody's.
    for address <- [to_string(ctx.named.email), "nobody@a.test"] do
      assert {:error, error} = add.(:log_viewer, address)
      assert inspect(error) =~ "Nobody called"
    end
  end
end
