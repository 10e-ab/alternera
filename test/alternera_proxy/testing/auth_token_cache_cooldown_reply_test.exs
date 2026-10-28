defmodule AlterneraProxy.Testing.AuthTokenCacheCooldownReplyTest do
  @moduledoc """
  A forced fetch inside the five-second cooldown answers with the token
  already in hand. The reply now says so, so the tab and the MCP tool can stop
  reporting a fetch that did not happen.
  """
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Test.StubInternalHttpClient, as: Stub
  alias AlterneraProxy.Testing.{AuthProfile, AuthTokenCache}

  setup do
    # AuthTokenFetcher dials the token endpoint THROUGH the proxy over Mint, so
    # there is no Req pipeline left to stub here — an unstubbed run makes a real
    # proxy dial and comes back 407. StubInternalHttpClient substitutes that
    # dial, and is global rather than process-scoped on purpose: the refresh
    # runs in a task under the AuthTokenCache GenServer, where a process-scoped
    # seam would be invisible (this is what Req.Test.allow/3 was doing before).
    Stub.install()

    tenant = AlterneraProxy.TestHelpers.create_tenant()

    profile =
      AuthProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Cooldown #{System.unique_integer([:positive])}",
          host_pattern: "idp.example.com",
          grant_type: :oauth2_client_credentials,
          token_url: "http://idp.example.com/token",
          client_id: "demo",
          client_secret: "s3cret"
        },
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id, authorize?: false)

    on_exit(fn -> AuthTokenCache.invalidate_profile(profile.id) end)

    Stub.stub(fn _req -> Stub.json(%{"access_token" => "tok", "expires_in" => 3600}) end)

    %{tenant_id: tenant.id, profile: profile}
  end

  test "the first force fetches, the repeat is marked suppressed", %{
    tenant_id: tenant_id,
    profile: profile
  } do
    assert {:ok, first} = AuthTokenCache.fetch_now(tenant_id, profile, nil)
    refute Map.get(first, :suppressed, false)

    assert {:ok, %{token: "tok", suppressed: true}} =
             AuthTokenCache.fetch_now(tenant_id, profile, nil)
  end
end
