defmodule ReactiveProxy.Plugins.AuthorizeTest do
  @moduledoc """
  The Authorize step: the token of the auth profile for the request's host
  goes into its Authorization header, the header is redacted in the
  recording, and a request no profile applies to, or whose token cannot be
  fetched, fails the step with `auth_failed`.

  async: false — the token endpoint is stubbed globally
  (`StubInternalHttpClient`) and the token cache is a named process.
  """
  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Plugins.Authorize
  alias ReactiveProxy.Test.StubInternalHttpClient, as: Stub
  alias ReactiveProxy.Testing.AuthHostMatcher
  alias ReactiveProxy.Testing.AuthProfile
  alias ReactiveProxy.Testing.AuthTokenCache

  setup do
    Stub.install()
    tenant = ReactiveProxy.TestHelpers.create_tenant()

    profile =
      AuthProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "ERP",
          host_pattern: "erp.example.test",
          grant_type: :oauth2_client_credentials,
          token_url: "https://erp.example.test/token",
          client_id: "demo",
          client_secret: "s3cret"
        },
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id, authorize?: false)

    AuthHostMatcher.invalidate(tenant.id)

    on_exit(fn ->
      AuthTokenCache.invalidate_profile(profile.id)
      AuthHostMatcher.invalidate(tenant.id)
    end)

    {:ok, tenant_id: tenant.id, profile: profile}
  end

  defp request(host, headers \\ %{"accept" => "application/json"}),
    do: %{
      method: "GET",
      url: "https://#{host}/main/PartCatalogSet",
      scheme: "https",
      host: host,
      port: 443,
      path: "/main/PartCatalogSet",
      headers: headers
    }

  defp context(tenant_id),
    do: %{
      tenant_id: tenant_id,
      pipeline_id: "p",
      pipeline_name: "erp · auth",
      step: "authorize",
      phase: :request
    }

  test "takes no settings" do
    assert {:ok, %{}} = Authorize.init(%{})
    assert {:error, [message]} = Authorize.init(%{"auth_profile_id" => "x"})
    assert message =~ "takes no settings"
  end

  test "sets the profile's token and redacts the header it wrote", %{tenant_id: tenant_id} do
    Stub.stub(fn _req -> Stub.json(%{"access_token" => "tok-1", "expires_in" => 3600}) end)

    assert {:cont, request, extras} =
             Authorize.request(request("erp.example.test"), %{}, context(tenant_id))

    assert request.headers["Authorization"] == "Bearer tok-1"
    assert request.headers["accept"] == "application/json"
    assert extras.directives.redact_headers == ["Authorization"]
    assert extras.summary == %{auth_profile: "ERP"}

    # What the door renews the token by on a 401 (`Proxy.AuthRenewal`): the
    # URL's origin and a hash of the value, never the token.
    assert %{url: "https://erp.example.test:443/", value_hash: hash} =
             extras.directives.authorization_renewal

    assert hash == :crypto.hash(:sha256, "Bearer tok-1")
  end

  test "keeps the case of an Authorization header the request already has", %{
    tenant_id: tenant_id
  } do
    Stub.stub(fn _req -> Stub.json(%{"access_token" => "tok-2", "expires_in" => 3600}) end)

    assert {:cont, request, extras} =
             Authorize.request(
               request("erp.example.test", %{"authorization" => "Basic old"}),
               %{},
               context(tenant_id)
             )

    assert request.headers == %{"authorization" => "Bearer tok-2"}
    assert extras.directives.redact_headers == ["authorization"]
  end

  test "a host no profile applies to fails with auth_failed", %{tenant_id: tenant_id} do
    assert {:error, "auth_failed", message} =
             Authorize.request(request("other.example.test"), %{}, context(tenant_id))

    assert message == "no enabled auth profile applies to https://other.example.test:443"
  end

  test "a token that cannot be fetched fails with auth_failed, naming the profile", %{
    tenant_id: tenant_id
  } do
    Stub.stub(fn _req ->
      {:ok, %{status: 401, headers: [], body: ~s({"error":"invalid_client"})}}
    end)

    assert {:error, "auth_failed", message} =
             Authorize.request(request("erp.example.test"), %{}, context(tenant_id))

    assert message =~ ~s(no token from auth profile "ERP")
    refute message =~ "s3cret"
  end

  test "in the preview it names the profile and fetches no token", %{tenant_id: tenant_id} do
    Stub.stub(fn _req -> flunk("the preview fetched a token") end)

    assert {:cont, request, extras} =
             Authorize.request(
               request("erp.example.test"),
               %{},
               Map.put(context(tenant_id), :dry_run?, true)
             )

    assert request.headers["Authorization"] == ~s{(token of auth profile "ERP")}
    assert extras.summary == %{auth_profile: "ERP"}
    # A preview sends nothing, so there is nothing to renew.
    refute Map.has_key?(extras.directives, :authorization_renewal)
  end

  test "on a reverse site it uses the site's upstream, not the public host", %{
    tenant_id: tenant_id
  } do
    Stub.stub(fn _req -> Stub.json(%{"access_token" => "tok-r", "expires_in" => 3600}) end)

    reverse =
      "public.example.test"
      |> request()
      |> Map.put(:upstream_url, "https://erp.example.test:443/")

    assert {:cont, request, _extras} = Authorize.request(reverse, %{}, context(tenant_id))
    assert request.headers["Authorization"] == "Bearer tok-r"
  end

  test "an IPv6 host is written in brackets in the message", %{tenant_id: tenant_id} do
    assert {:error, "auth_failed", message} =
             Authorize.request(
               %{headers: %{}, url: "https://[::1]:8443/x"},
               %{},
               context(tenant_id)
             )

    assert message == "no enabled auth profile applies to https://[::1]:8443"
  end

  test "a request with no tenant says so" do
    assert {:error, "auth_failed", message} =
             Authorize.request(request("erp.example.test"), %{}, context(nil))

    assert message == "the request belongs to no tenant, so no auth profile applies"
  end
end
