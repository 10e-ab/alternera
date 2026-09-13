defmodule ReactiveProxy.Testing.AuthTokenCacheCooldownReplyTest do
  @moduledoc """
  A forced fetch inside the five-second cooldown answers with the token
  already in hand. The reply now says so, so the tab and the MCP tool can stop
  reporting a fetch that did not happen.
  """
  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Testing.{AuthProfile, AuthTokenCache}

  setup do
    Application.put_env(:reactive_proxy, :auth_token_fetcher_req_options,
      plug: {Req.Test, AuthTokenCacheCooldownReplyTest}
    )

    on_exit(fn -> Application.delete_env(:reactive_proxy, :auth_token_fetcher_req_options) end)

    tenant = ReactiveProxy.TestHelpers.create_tenant()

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

    Req.Test.stub(AuthTokenCacheCooldownReplyTest, fn conn ->
      Req.Test.json(conn, %{"access_token" => "tok", "expires_in" => 3600})
    end)

    Req.Test.allow(AuthTokenCacheCooldownReplyTest, self(), Process.whereis(AuthTokenCache))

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
