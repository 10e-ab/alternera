defmodule AlterneraProxy.BodyStorageOverflowStrategyTest do
  @moduledoc """
  The overflow strategy an exchange records a body over the inline
  threshold with (`BodyStorage.overflow_strategy_for/3`): a Configuration
  step's `large_body_recording` from the matched pipelines' directives,
  else the tenant's large-payload file domains.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.Proxy.ExchangeMetadata

  @url "https://api.example.com/customers"

  setup do
    tenant =
      Tenant
      |> Ash.Changeset.for_create(:create, %{
        name: "Overflow #{System.unique_integer([:positive])}"
      })
      |> Ash.create!(authorize?: false)

    {:ok, tenant: tenant}
  end

  defp listing(tenant, domains) do
    tenant
    |> Ash.Changeset.for_update(:update_recording, %{save_large_payload_to_file_domains: domains})
    |> Ash.update!(authorize?: false)
  end

  defp meta(strategy), do: %ExchangeMetadata{directives: %{large_body_recording: strategy}}

  test "without an override the tenant's list decides", %{tenant: tenant} do
    assert BodyStorage.overflow_strategy_for(@url, tenant.id, %ExchangeMetadata{}) == :truncate
    assert BodyStorage.overflow_strategy_for(@url, tenant.id, nil) == :truncate

    listing(tenant, ["api.example.com"])
    assert BodyStorage.overflow_strategy_for(@url, tenant.id, nil) == :spill_to_file
  end

  test "an override replaces the tenant's list both ways", %{tenant: tenant} do
    assert BodyStorage.overflow_strategy_for(@url, tenant.id, meta(:spill_to_file)) ==
             :spill_to_file

    listing(tenant, ["api.example.com"])
    assert BodyStorage.overflow_strategy_for(@url, tenant.id, meta(:truncate)) == :truncate
  end

  test "an exchange without a tenant truncates" do
    assert BodyStorage.overflow_strategy_for(@url, nil, meta(:spill_to_file)) == :truncate
  end
end
