defmodule Alternera.Testing.EnvironmentPolicyTest do
  @moduledoc """
  `Environment`'s create policy was `authorize_if always()` with no licence
  gate, so any authenticated user could create environments in any tenant over
  the API. Writes now need the `environments` feature and the roles
  `Variable` asks for.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Testing.Environment
  alias AlterneraWeb.Components.EnvironmentTag

  setup do
    %{tenant: Alternera.TestHelpers.create_tenant()}
  end

  defp create(tenant, user, name) do
    Environment
    |> Ash.Changeset.for_create(:create, %{name: name}, tenant: tenant.id, actor: user)
    |> Ash.create(tenant: tenant.id, actor: user)
  end

  test "a tenant admin member can create", %{tenant: tenant} do
    user = Alternera.TestHelpers.create_user()
    Alternera.TestHelpers.create_membership(user, tenant, "tenant_admin")

    assert {:ok, _} = create(tenant, user, "Allowed")
  end

  test "a developer member is refused", %{tenant: tenant} do
    user = Alternera.TestHelpers.create_user()
    Alternera.TestHelpers.create_membership(user, tenant, "developer")

    assert {:error, %Ash.Error.Forbidden{}} = create(tenant, user, "Developer")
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

  describe "a tenant without Saved" do
    test "the screens' list makes it, first, moving the others down", %{tenant: tenant} do
      {:ok, saved} = Environment.saved(tenant.id)

      Environment
      |> Ash.Changeset.for_create(:create, %{name: "QA"}, tenant: tenant.id)
      |> Ash.create!(tenant: tenant.id, authorize?: false)

      Alternera.Repo.query!("DELETE FROM environments WHERE id = $1", [
        Ecto.UUID.dump!(saved.id)
      ])

      assert {:ok, nil} = Environment.saved(tenant.id)
      admin = Alternera.TestHelpers.create_user()
      Alternera.TestHelpers.create_membership(admin, tenant, "tenant_admin")

      assert [%{name: "Saved", builtin: true, position: 1}, %{name: "QA", position: 3}] =
               EnvironmentTag.stages(tenant.id, admin)

      # Made once: a second call finds it.
      assert {:ok, %{name: "Saved"}} = Environment.ensure_saved(tenant.id)
    end
  end

  describe "live on arrival" do
    test "is for an environment that takes releases", %{tenant: tenant} do
      assert {:error, %Ash.Error.Invalid{} = error} =
               Environment
               |> Ash.Changeset.for_create(
                 :create,
                 %{name: "Dev", source: :saves, git_branch: "dev", activate_on_arrival: true},
                 tenant: tenant.id
               )
               |> Ash.create(tenant: tenant.id, authorize?: false)

      assert Exception.message(error) =~ "is for an environment that takes releases"
    end
  end

  describe "reorder" do
    setup %{tenant: tenant} do
      envs =
        for name <- ~w(Dev QA) do
          Environment
          |> Ash.Changeset.for_create(:create, %{name: name}, tenant: tenant.id)
          |> Ash.create!(tenant: tenant.id, authorize?: false)
        end

      {:ok, saved} = Environment.saved(tenant.id)
      %{ids: Enum.map(envs, & &1.id), saved: saved.id}
    end

    defp reorder(tenant, user, ids), do: Environment.reorder(ids, tenant: tenant.id, actor: user)

    test "a tenant admin member can reorder", %{tenant: tenant, ids: [dev, qa], saved: saved} do
      user = Alternera.TestHelpers.create_user()
      Alternera.TestHelpers.create_membership(user, tenant, "tenant_admin")

      assert {:ok, [^saved, ^qa, ^dev]} = reorder(tenant, user, [saved, qa, dev])

      assert [{"Saved", 1}, {"QA", 2}, {"Dev", 3}] =
               Environment.by_tenant!(tenant.id, tenant: tenant.id, authorize?: false)
               |> Enum.map(&{&1.name, &1.position})
    end

    test "a developer member is refused", %{tenant: tenant, ids: [dev, qa], saved: saved} do
      user = Alternera.TestHelpers.create_user()
      Alternera.TestHelpers.create_membership(user, tenant, "developer")

      assert {:error, %Ash.Error.Forbidden{}} = reorder(tenant, user, [saved, qa, dev])
    end

    test "Saved stays first", %{tenant: tenant, ids: [dev, qa], saved: saved} do
      user = Alternera.TestHelpers.create_user()
      Alternera.TestHelpers.create_membership(user, tenant, "tenant_admin")

      assert {:ok, [^saved, ^dev, ^qa]} = reorder(tenant, user, [dev, saved, qa])

      assert [{"Saved", 1}, {"Dev", 2}, {"QA", 3}] =
               Environment.by_tenant!(tenant.id, tenant: tenant.id, authorize?: false)
               |> Enum.map(&{&1.name, &1.position})
    end

    test "a log_viewer member is refused", %{tenant: tenant, ids: [dev, qa], saved: saved} do
      user = Alternera.TestHelpers.create_user()
      Alternera.TestHelpers.create_membership(user, tenant, "log_viewer")

      assert {:error, %Ash.Error.Forbidden{}} = reorder(tenant, user, [saved, qa, dev])
    end

    test "without the environments feature a tenant admin is refused", %{
      tenant: tenant,
      ids: [dev, qa],
      saved: saved
    } do
      user = Alternera.TestHelpers.create_user()
      Alternera.TestHelpers.create_membership(user, tenant, "tenant_admin")
      Alternera.Licensing.put_test_override(:features, %{environments: false})

      assert {:error, %Ash.Error.Forbidden{}} = reorder(tenant, user, [saved, qa, dev])
    end
  end

  describe "the built-in Saved environment" do
    setup %{tenant: tenant} do
      user = Alternera.TestHelpers.create_user()
      Alternera.TestHelpers.create_membership(user, tenant, "tenant_admin")
      {:ok, saved} = Environment.saved(tenant.id)
      %{user: user, saved: saved}
    end

    test "every tenant has it: first, following saves, on this installation", %{saved: saved} do
      assert %{name: "Saved", builtin: true, source: :saves, location: :local, position: 1} =
               saved
    end

    test "ensure_saved/1 makes no second one", %{tenant: tenant, saved: saved} do
      assert {:ok, %{id: id}} = Environment.ensure_saved(tenant.id)
      assert id == saved.id
    end

    test "cannot be deleted, with or without the licence", %{
      tenant: tenant,
      user: user,
      saved: saved
    } do
      assert {:error, error} = Ash.destroy(saved, tenant: tenant.id, actor: user)
      assert Exception.message(error) =~ "cannot be deleted"

      Alternera.Licensing.put_test_override(:features, %{environments: false})
      assert {:error, _} = Ash.destroy(saved, tenant: tenant.id, actor: user)
    end

    test "keeps following saves here, but can be renamed", %{
      tenant: tenant,
      user: user,
      saved: saved
    } do
      update = fn attrs ->
        saved
        |> Ash.Changeset.for_update(:update, attrs, tenant: tenant.id, actor: user)
        |> Ash.update(tenant: tenant.id, actor: user)
      end

      assert {:error, error} = update.(%{source: :releases})
      assert Exception.message(error) =~ "of the built-in Saved environment is saves"

      assert {:error, _} = update.(%{location: :remote, git_branch: "prod"})
      assert {:ok, %{name: "Dev", builtin: true}} = update.(%{name: "Dev"})
    end
  end
end
