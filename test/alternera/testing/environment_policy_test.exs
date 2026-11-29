defmodule Alternera.Testing.EnvironmentPolicyTest do
  @moduledoc """
  `Environment`'s create policy was `authorize_if always()` with no licence
  gate, so any authenticated user could create environments in any tenant over
  the API. Writes now need the `environments` feature and the roles
  `Variable` asks for.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Testing.Environment

  setup do
    %{tenant: Alternera.TestHelpers.create_tenant()}
  end

  defp create(tenant, user, name) do
    Environment
    |> Ash.Changeset.for_create(:create, %{name: name}, tenant: tenant.id, actor: user)
    |> Ash.create(tenant: tenant.id, actor: user)
  end

  test "a test_admin member can create", %{tenant: tenant} do
    user = Alternera.TestHelpers.create_user()
    Alternera.TestHelpers.create_membership(user, tenant, "test_admin")

    assert {:ok, _} = create(tenant, user, "Allowed")
  end

  test "a non-member is refused", %{tenant: tenant} do
    user = Alternera.TestHelpers.create_user()

    assert {:error, %Ash.Error.Forbidden{}} = create(tenant, user, "Outsider")
  end

  test "a log_viewer member is refused", %{tenant: tenant} do
    user = Alternera.TestHelpers.create_user()
    Alternera.TestHelpers.create_membership(user, tenant, "log_viewer")

    assert {:error, %Ash.Error.Forbidden{}} = create(tenant, user, "Viewer")
  end

  test "without the environments feature even a tenant admin is refused", %{tenant: tenant} do
    user = Alternera.TestHelpers.create_user()
    Alternera.TestHelpers.create_membership(user, tenant, "tenant_admin")
    Alternera.Licensing.put_test_override(:features, %{environments: false})

    assert {:error, %Ash.Error.Forbidden{}} = create(tenant, user, "Unlicensed")
  end

  describe "reorder" do
    setup %{tenant: tenant} do
      envs =
        for name <- ~w(Dev QA) do
          Environment
          |> Ash.Changeset.for_create(:create, %{name: name}, tenant: tenant.id)
          |> Ash.create!(tenant: tenant.id, authorize?: false)
        end

      %{ids: Enum.map(envs, & &1.id)}
    end

    defp reorder(tenant, user, ids), do: Environment.reorder(ids, tenant: tenant.id, actor: user)

    test "a test_admin member can reorder", %{tenant: tenant, ids: [dev, qa]} do
      user = Alternera.TestHelpers.create_user()
      Alternera.TestHelpers.create_membership(user, tenant, "test_admin")

      assert {:ok, [^qa, ^dev]} = reorder(tenant, user, [qa, dev])

      assert [{"QA", 1}, {"Dev", 2}] =
               Environment.by_tenant!(tenant.id, tenant: tenant.id, authorize?: false)
               |> Enum.map(&{&1.name, &1.position})
    end

    test "a log_viewer member is refused", %{tenant: tenant, ids: [dev, qa]} do
      user = Alternera.TestHelpers.create_user()
      Alternera.TestHelpers.create_membership(user, tenant, "log_viewer")

      assert {:error, %Ash.Error.Forbidden{}} = reorder(tenant, user, [qa, dev])
    end

    test "without the environments feature a tenant admin is refused", %{
      tenant: tenant,
      ids: [dev, qa]
    } do
      user = Alternera.TestHelpers.create_user()
      Alternera.TestHelpers.create_membership(user, tenant, "tenant_admin")
      Alternera.Licensing.put_test_override(:features, %{environments: false})

      assert {:error, %Ash.Error.Forbidden{}} = reorder(tenant, user, [qa, dev])
    end
  end
end
