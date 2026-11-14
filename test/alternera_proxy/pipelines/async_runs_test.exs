defmodule AlterneraProxy.Pipelines.AsyncRunsTest do
  @moduledoc """
  The tenant's limit on Async runs in flight (`AsyncRuns.tenant_cap/1`):
  the tenant's `max_async_runs` setting, the default without a tenant, and
  the VM-wide `:max_async_runs` override over both.

  `async: false`: the override is VM-wide config.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers, only: [create_tenant: 1]

  alias AlterneraProxy.Pipelines.AsyncRuns
  alias AlterneraProxy.SettingsCache

  setup do
    previous = Application.get_env(:alternera_proxy, :max_async_runs)
    Application.delete_env(:alternera_proxy, :max_async_runs)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :max_async_runs, previous),
        else: Application.delete_env(:alternera_proxy, :max_async_runs)
    end)

    {:ok, tenant: create_tenant(%{})}
  end

  defp set_cap(tenant, cap) do
    updated =
      tenant
      |> Ash.Changeset.for_update(:update_async, %{max_async_runs: cap})
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, updated)
  end

  test "is the tenant's setting, 50 by default", %{tenant: tenant} do
    assert AsyncRuns.tenant_cap(tenant.id) == 50

    set_cap(tenant, 7)
    assert AsyncRuns.tenant_cap(tenant.id) == 7
  end

  test "is the default without a tenant" do
    assert AsyncRuns.tenant_cap(nil) == 50
  end

  test "the config override wins over the setting", %{tenant: tenant} do
    set_cap(tenant, 7)
    Application.put_env(:alternera_proxy, :max_async_runs, 2)

    assert AsyncRuns.tenant_cap(tenant.id) == 2
  end
end
