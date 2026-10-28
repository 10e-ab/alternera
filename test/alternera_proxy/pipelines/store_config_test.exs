defmodule AlterneraProxy.Pipelines.StoreConfigTest do
  @moduledoc """
  `Pipelines.StoreConfig` (spec 062): name format, uniqueness per tenant,
  the upsert, tenant admins write and members read, and the cascade on
  tenant delete.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.StoreConfig
  alias AlterneraProxy.TestHelpers

  setup do
    {:ok, tenant: TestHelpers.create_tenant()}
  end

  defp member(tenant, role) do
    user = TestHelpers.create_user()
    TestHelpers.create_membership(user, tenant, role)
    user
  end

  defp make(tenant, name, attrs \\ %{}, opts \\ [authorize?: false]) do
    StoreConfig.create(
      Map.merge(%{tenant_id: tenant.id, name: name}, attrs),
      Keyword.put_new(opts, :tenant, tenant.id)
    )
  end

  describe "name" do
    test "accepts letters, digits, underscore, dot, hyphen", %{tenant: tenant} do
      assert {:ok, %{name: "Abc_1.x-y"}} = make(tenant, "Abc_1.x-y")
    end

    test "refuses other characters, empty and over 64", %{tenant: tenant} do
      for name <- ["has space", "slash/x", "", String.duplicate("a", 65), "é"] do
        assert {:error, %Ash.Error.Invalid{}} = make(tenant, name), "#{inspect(name)}"
      end
    end

    test "is unique per tenant, but may repeat across tenants", %{tenant: tenant} do
      other = TestHelpers.create_tenant()

      assert {:ok, _} = make(tenant, "shared")
      assert {:error, %Ash.Error.Invalid{}} = make(tenant, "shared")
      assert {:ok, _} = make(other, "shared")
    end
  end

  describe "attributes" do
    test "defaults and constraints", %{tenant: tenant} do
      assert {:ok, config} = make(tenant, "d")
      assert config.secret == false
      assert is_nil(config.default_ttl_seconds)

      assert {:ok, _} = make(tenant, "ttl0", %{default_ttl_seconds: 0})
      assert {:error, _} = make(tenant, "neg", %{default_ttl_seconds: -1})
      assert {:error, _} = make(tenant, "me", %{max_entries: 0})
      assert {:error, _} = make(tenant, "mv", %{max_value_bytes: 0})
      assert {:error, _} = make(tenant, "mb", %{max_bytes: 0})
      assert {:ok, _} = make(tenant, "big", %{max_bytes: 8_000_000_000})
      assert {:error, _} = make(tenant, "desc", %{description: String.duplicate("x", 501)})
    end
  end

  describe "code interface" do
    test "list_for_tenant, get_by_name and upsert", %{tenant: tenant} do
      other = TestHelpers.create_tenant()
      {:ok, _} = make(tenant, "b")
      {:ok, _} = make(tenant, "a")
      {:ok, _} = make(other, "c")

      assert ["a", "b"] =
               tenant.id
               |> StoreConfig.list_for_tenant!(authorize?: false, tenant: tenant.id)
               |> Enum.map(& &1.name)

      assert {:ok, %{name: "a"}} =
               StoreConfig.get_by_name(tenant.id, "a", authorize?: false, tenant: tenant.id)

      assert {:ok, nil} =
               StoreConfig.get_by_name(tenant.id, "c", authorize?: false, tenant: tenant.id)

      {:ok, first} =
        StoreConfig.upsert(tenant.id, "up", %{max_entries: 5},
          authorize?: false,
          tenant: tenant.id
        )

      {:ok, second} =
        StoreConfig.upsert(tenant.id, "up", %{max_entries: 9},
          authorize?: false,
          tenant: tenant.id
        )

      assert first.id == second.id
      assert second.max_entries == 9

      assert length(StoreConfig.list_for_tenant!(tenant.id, authorize?: false, tenant: tenant.id)) ==
               3
    end

    test "update and destroy", %{tenant: tenant} do
      {:ok, config} = make(tenant, "u")

      assert {:ok, %{secret: true}} =
               StoreConfig.update(config, %{secret: true},
                 authorize?: false,
                 tenant: config.tenant_id
               )

      assert :ok = StoreConfig.destroy(config, authorize?: false, tenant: config.tenant_id)

      assert {:ok, nil} =
               StoreConfig.get_by_name(tenant.id, "u", authorize?: false, tenant: tenant.id)
    end
  end

  describe "policies" do
    test "tenant_admin writes", %{tenant: tenant} do
      admin = member(tenant, "tenant_admin")
      assert {:ok, config} = make(tenant, "w", %{}, actor: admin)

      assert {:ok, _} =
               StoreConfig.update(config, %{description: "x"},
                 actor: admin,
                 tenant: config.tenant_id
               )

      assert :ok = StoreConfig.destroy(config, actor: admin, tenant: config.tenant_id)
    end

    test "other roles cannot write but can read", %{tenant: tenant} do
      {:ok, config} = make(tenant, "r")

      for role <- ["test_admin", "log_viewer"] do
        user = member(tenant, role)
        assert {:error, %Ash.Error.Forbidden{}} = make(tenant, "x-#{role}", %{}, actor: user)

        assert {:error, %Ash.Error.Forbidden{}} =
                 StoreConfig.update(config, %{description: "x"},
                   actor: user,
                   tenant: config.tenant_id
                 )

        assert {:error, %Ash.Error.Forbidden{}} =
                 StoreConfig.destroy(config, actor: user, tenant: config.tenant_id)

        assert [%{name: "r"}] =
                 StoreConfig.list_for_tenant!(tenant.id, actor: user, tenant: tenant.id)
      end
    end

    test "a member of another tenant sees nothing and cannot write", %{tenant: tenant} do
      other = TestHelpers.create_tenant()
      outsider = member(other, "tenant_admin")
      {:ok, _} = make(tenant, "private")

      assert [] = StoreConfig.list_for_tenant!(tenant.id, actor: outsider, tenant: tenant.id)
      assert {:error, %Ash.Error.Forbidden{}} = make(tenant, "nope", %{}, actor: outsider)
    end
  end

  test "rows go with the tenant", %{tenant: tenant} do
    {:ok, _} = make(tenant, "gone")

    AlterneraProxy.Repo.query!("DELETE FROM tenants WHERE id = $1", [
      Ecto.UUID.dump!(tenant.id)
    ])

    assert [] = StoreConfig.list_for_tenant!(tenant.id, authorize?: false, tenant: tenant.id)
  end
end
