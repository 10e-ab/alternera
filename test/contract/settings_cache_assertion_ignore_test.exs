defmodule AlterneraProxy.SettingsCacheAssertionIgnoreTest do
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.TestExecutor

  # The assertion hot path reads the tenant's global ignore paths from this
  # cache rather than loading the tenant per evaluated request. If they stop
  # riding the cache the feature silently does nothing at serving time, which
  # is exactly the kind of break no assertion test would notice.

  setup do
    {:ok, tenant} =
      Tenant.create(
        %{name: "Assertion Ignore Tenant #{System.unique_integer([:positive])}"},
        authorize?: false
      )

    %{tenant: tenant}
  end

  test "assertion ignore patterns are cached and readable", %{tenant: tenant} do
    {:ok, updated} =
      tenant
      |> Ash.Changeset.for_update(
        :update_testing,
        %{
          assertion_ignored_field_patterns: [
            %{"path" => "$.created_date", "reason" => "volatile"}
          ]
        },
        authorize?: false
      )
      |> Ash.update(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, updated)

    settings = SettingsCache.get_settings(tenant.id)

    assert settings[:assertion_ignored_field_patterns] == [
             %{"path" => "$.created_date", "reason" => "volatile"}
           ]

    assert TestExecutor.tenant_assertion_ignore_patterns(tenant.id) == [
             %{"path" => "$.created_date", "reason" => "volatile"}
           ]
  end

  test "a tenant with none configured yields no global rules", %{tenant: tenant} do
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    assert SettingsCache.get_settings(tenant.id)[:assertion_ignored_field_patterns] == []
    assert TestExecutor.tenant_assertion_ignore_patterns(tenant.id) == []
  end

  test "an unknown tenant means no global rules, not a crash" do
    assert TestExecutor.tenant_assertion_ignore_patterns(Ecto.UUID.generate()) == []
    assert TestExecutor.tenant_assertion_ignore_patterns(nil) == []
  end
end
