defmodule AlterneraProxy.Testing.ProbeExecutorHostAuthSchemeTest do
  @moduledoc """
  A probe to an `http://` URL does not get a host-bound profile's token by
  default (INT-7 part c). The profile here holds an expired static token, so a
  probe that matches it fails with `auth_token_fetch_failed` before anything is
  sent; a probe that does not match it goes on to the request.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Testing.{AuthHostMatcher, AuthProfile, ProbeExecutor, Test}

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    on_exit(fn -> AuthHostMatcher.invalidate(tenant.id) end)
    {:ok, tenant: tenant}
  end

  defp create_profile(tenant, attrs) do
    base = %{
      name: "P-#{System.unique_integer([:positive])}",
      host_pattern: "probe-auth.example.com",
      grant_type: :static_token,
      static_token: "tok-static",
      static_token_expires_at: DateTime.add(DateTime.utc_now(), -60, :second)
    }

    AuthProfile
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs), tenant: tenant.id)
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  defp create_probe(tenant, url) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Probe #{System.unique_integer([:positive])}",
        type: :probe,
        enabled: true,
        status_code: 200,
        target_url: url,
        timeout_ms: 1_000,
        conditions: %{}
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp failure_reason(tenant, url) do
    probe = create_probe(tenant, url)
    {:ok, execution} = ProbeExecutor.execute(probe, tenant.id, triggered_by: :manual)
    execution.failure_reason || ""
  end

  test "https gets the profile (the expired token fails the probe)", %{tenant: tenant} do
    create_profile(tenant, %{})

    assert failure_reason(tenant, "https://probe-auth.example.com/x") =~ "auth_token_fetch_failed"
  end

  test "http goes out without the profile by default", %{tenant: tenant} do
    create_profile(tenant, %{})

    refute failure_reason(tenant, "http://probe-auth.example.com/x") =~ "auth_token_fetch_failed"
  end

  test "http gets the profile once allow_http is set", %{tenant: tenant} do
    create_profile(tenant, %{allow_http: true})

    assert failure_reason(tenant, "http://probe-auth.example.com/x") =~ "auth_token_fetch_failed"
  end
end
