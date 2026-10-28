defmodule AlterneraProxy.Accounts.TenantMaskingAccessGateTest do
  @moduledoc """
  `allow_filter_on_masked_data` is the licensed `:masking_access` feature
  (`Tenant.licensed_settings_gates/0`): turning it ON is gated the same way
  the other licensed settings groups are (`ChangingAnyAttribute` +
  `FeatureEnabled`), reverting to the restricted default always stays
  possible, and `Settings.get_effective_allow_filter_on_masked_data/1`
  reports unrestricted whatever is stored while the feature is off.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Settings

  setup do
    tenant = create_tenant(%{allow_filter_on_masked_data: false})
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")

    %{tenant: tenant, admin: admin}
  end

  describe "the Ash policy gate" do
    test "forbidden without the license", ctx do
      Licensing.put_test_override(:features, %{masking_access: false})

      assert {:error, %Ash.Error.Forbidden{}} =
               ctx.tenant
               |> Ash.Changeset.for_update(:update_masking, %{allow_filter_on_masked_data: true})
               |> Ash.update(actor: ctx.admin)
    end

    test "allowed with the license", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})

      assert {:ok, updated} =
               ctx.tenant
               |> Ash.Changeset.for_update(:update_masking, %{allow_filter_on_masked_data: true})
               |> Ash.update(actor: ctx.admin)

      assert updated.allow_filter_on_masked_data
    end

    test "reverting to the default stays possible after a license lapse", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})

      {:ok, flagged} =
        ctx.tenant
        |> Ash.Changeset.for_update(:update_masking, %{allow_filter_on_masked_data: true})
        |> Ash.update(actor: ctx.admin)

      Licensing.put_test_override(:features, %{masking_access: false})

      assert {:ok, reverted} =
               flagged
               |> Ash.Changeset.for_update(:update_masking, %{allow_filter_on_masked_data: false})
               |> Ash.update(actor: ctx.admin)

      refute reverted.allow_filter_on_masked_data
    end

    test "an unrelated masking-group field is not gated", ctx do
      Licensing.put_test_override(:features, %{masking_access: false})

      assert {:ok, updated} =
               ctx.tenant
               |> Ash.Changeset.for_update(:update_masking, %{mask_headers: ["x-secret"]})
               |> Ash.update(actor: ctx.admin)

      assert updated.mask_headers == ["x-secret"]
    end
  end

  describe "strip_unlicensed_settings/1" do
    test "drops a non-default allow_filter_on_masked_data without the license" do
      Licensing.put_test_override(:features, %{masking_access: false})

      {kept, stripped} = Tenant.strip_unlicensed_settings(%{allow_filter_on_masked_data: true})

      refute Map.has_key?(kept, :allow_filter_on_masked_data)
      assert {:masking_access, [:allow_filter_on_masked_data]} in stripped
    end

    test "keeps it with the license" do
      Licensing.put_test_override(:features, %{masking_access: true})

      {kept, stripped} = Tenant.strip_unlicensed_settings(%{allow_filter_on_masked_data: true})

      assert kept.allow_filter_on_masked_data == true
      assert stripped == []
    end
  end

  describe "Settings.get_effective_allow_filter_on_masked_data/1" do
    test "reports unrestricted while the feature is off, whatever is stored", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})

      {:ok, tenant} =
        ctx.tenant
        |> Ash.Changeset.for_update(:update_masking, %{allow_filter_on_masked_data: false})
        |> Ash.update(actor: ctx.admin)

      AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      Licensing.put_test_override(:features, %{masking_access: false})

      assert Settings.get_effective_allow_filter_on_masked_data(tenant.id)
      refute Settings.get_allow_filter_on_masked_data(tenant.id)
    end

    test "reports the stored (restricted) value while licensed", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})
      AlterneraProxy.SettingsCache.update_tenant_settings_sync(ctx.tenant.id, ctx.tenant)

      refute Settings.get_effective_allow_filter_on_masked_data(ctx.tenant.id)
    end
  end
end
