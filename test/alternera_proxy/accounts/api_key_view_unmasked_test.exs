defmodule AlterneraProxy.Accounts.ApiKeyViewUnmaskedTest do
  @moduledoc """
  Setting an API key's `view_unmasked` to `true` requires the licensed
  `:masking_access` feature and caps it by what the writer (the key's
  creator or editor) may themselves grant
  (`AlterneraProxy.MaskingAccess.user_permits_unmasked?/2`), the same
  convention `validate_role_cap/3` follows for a key's role. A tenant-less
  key (`:super_admin`, no `tenant_id`) is allowed only for a currently
  licensed super admin. Clearing the flag is always allowed.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.Licensing

  setup do
    tenant = create_tenant()
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")

    viewer = create_user(%{})
    create_membership(viewer, tenant, "log_viewer")

    %{tenant: tenant, admin: admin, viewer: viewer}
  end

  defp create_attrs(user, tenant, extra) do
    Map.merge(
      %{
        user_id: user.id,
        tenant_id: tenant.id,
        name: "key #{System.unique_integer([:positive])}",
        role: :log_viewer,
        expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
      },
      extra
    )
  end

  defp create_key(actor, attrs) do
    ApiKey
    |> Ash.Changeset.for_create(:create, attrs, actor: actor, authorize?: false)
    |> Ash.create()
  end

  defp update_key(key, attrs, actor) do
    key
    |> Ash.Changeset.for_update(:update, attrs, actor: actor, authorize?: false)
    |> Ash.update()
  end

  describe "create" do
    test "a tenant admin may create a key with the flag once licensed", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})

      assert {:ok, key} =
               create_key(ctx.admin, create_attrs(ctx.admin, ctx.tenant, %{view_unmasked: true}))

      assert key.view_unmasked
    end

    test "refused without the license", ctx do
      Licensing.put_test_override(:features, %{masking_access: false})

      assert {:error, error} =
               create_key(ctx.admin, create_attrs(ctx.admin, ctx.tenant, %{view_unmasked: true}))

      assert Exception.message(error) =~ "view_unmasked: requires a license"
    end

    test "a log_viewer cannot create a key with the flag for themselves", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})

      assert {:error, error} =
               create_key(
                 ctx.viewer,
                 create_attrs(ctx.viewer, ctx.tenant, %{view_unmasked: true})
               )

      assert Exception.message(error) =~ "view_unmasked"
    end

    test "false is always accepted", ctx do
      Licensing.put_test_override(:features, %{masking_access: false})

      assert {:ok, key} =
               create_key(
                 ctx.viewer,
                 create_attrs(ctx.viewer, ctx.tenant, %{view_unmasked: false})
               )

      refute key.view_unmasked
    end

    test "a tenant-less super_admin key: allowed only for a licensed super admin", _ctx do
      Licensing.put_test_override(:features, %{masking_access: true})
      Licensing.put_test_override(:pro, true)

      super_admin = create_user(%{is_super_admin: true})

      attrs = %{
        user_id: super_admin.id,
        name: "super key #{System.unique_integer([:positive])}",
        role: :super_admin,
        view_unmasked: true,
        expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
      }

      assert {:ok, key} = create_key(super_admin, attrs)
      assert key.view_unmasked
      assert is_nil(key.tenant_id)
    end

    test "a tenant-less key is refused for a non-super-admin actor", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})

      attrs = %{
        user_id: ctx.admin.id,
        tenant_id: nil,
        name: "tenantless #{System.unique_integer([:positive])}",
        role: :log_viewer,
        view_unmasked: true,
        expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
      }

      assert {:error, error} = create_key(ctx.admin, attrs)
      assert Exception.message(error) =~ "view_unmasked"
    end
  end

  describe "update" do
    test "clearing the flag stays possible after a license lapse", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})

      {:ok, key} =
        create_key(ctx.admin, create_attrs(ctx.admin, ctx.tenant, %{view_unmasked: true}))

      Licensing.put_test_override(:features, %{masking_access: false})

      assert {:ok, cleared} = update_key(key, %{view_unmasked: false}, ctx.admin)
      refute cleared.view_unmasked
    end

    test "an unrelated update (name unchanged) is not re-gated", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})

      {:ok, key} =
        create_key(ctx.admin, create_attrs(ctx.admin, ctx.tenant, %{view_unmasked: true}))

      Licensing.put_test_override(:features, %{masking_access: false})

      assert {:ok, updated} = update_key(key, %{disabled: false}, ctx.admin)
      assert updated.view_unmasked
    end
  end
end
