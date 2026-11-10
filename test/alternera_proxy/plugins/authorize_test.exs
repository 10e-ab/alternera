defmodule AlterneraProxy.Plugins.AuthorizeTest do
  @moduledoc """
  The Authorize step: the token of the auth profile for the request's host
  goes into its Authorization header, the header is redacted in the
  recording, and a request no profile applies to, or whose token cannot be
  fetched, fails the step with `auth_failed`.

  async: false — the token endpoint is stubbed globally
  (`StubInternalHttpClient`) and the token cache is a named process.
  """
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugins.Authorize
  alias AlterneraProxy.Test.StubInternalHttpClient, as: Stub
  alias AlterneraProxy.Testing.AuthHostMatcher
  alias AlterneraProxy.Testing.AuthProfile
  alias AlterneraProxy.Testing.AuthTokenCache

  setup do
    Stub.install()
    tenant = AlterneraProxy.TestHelpers.create_tenant()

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

  # The step as the runner runs it (`call/3` through the kit), its writes
  # applied to the request: `{:cont, request, extras}` as a phase answers.
  defp authorize(request, _opts, context) do
    context =
      PluginTest.context(Map.merge(%{side: :request, exchange_request: request}, context))

    case PluginTest.run_step(PluginTest.step!(Authorize, %{}), :request, request, context) do
      {:cont, _request, extras} -> {:cont, written(request, extras.writes), extras}
      other -> other
    end
  end

  defp written(request, writes) do
    view = %{Location.empty_view() | request: request}

    Enum.reduce(writes, view, fn {location, value}, view ->
      {:ok, view} = Location.write(location, value, view)
      view
    end).request
  end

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
             authorize(request("erp.example.test"), %{}, context(tenant_id))

    assert request.headers["Authorization"] == "Bearer tok-1"
    assert request.headers["accept"] == "application/json"
    assert extras.directives.redact_headers == ["Authorization"]
    assert %{auth_profile: "ERP"} = extras.summary

    # What the door renews the token by on a 401 (`Proxy.AuthRenewal`): the
    # URL's origin and a hash of the value, never the token.
    assert %{url: "https://erp.example.test:443/", value_hash: hash} =
             extras.directives.authorization_renewal

    assert hash == :crypto.hash(:sha256, "Bearer tok-1")
  end

  test "a fetched token is outbound time, a cached one is not", %{tenant_id: tenant_id} do
    Stub.stub(fn _req -> Stub.json(%{"access_token" => "tok-1", "expires_in" => 3600}) end)

    assert {:cont, _request, %{summary: %{outbound_us: fetched}}} =
             authorize(request("erp.example.test"), %{}, context(tenant_id))

    assert fetched > 0

    assert {:cont, _request, %{summary: summary}} =
             authorize(request("erp.example.test"), %{}, context(tenant_id))

    assert summary == %{auth_profile: "ERP"}
  end

  test "a remembered failure is no outbound time: nothing left the proxy", %{
    tenant_id: tenant_id
  } do
    Stub.stub(fn _req ->
      {:ok, %{status: 401, headers: [], body: ~s({"error":"invalid_client"})}}
    end)

    assert {:error, "auth_failed", _message, %{outbound_us: fetched}} =
             authorize(request("erp.example.test"), %{}, context(tenant_id))

    assert fetched > 0
    Stub.stub(fn _req -> flunk("a remembered failure fetched again") end)

    assert {:error, "auth_failed", _message, %{outbound_us: 0}} =
             authorize(request("erp.example.test"), %{}, context(tenant_id))
  end

  test "keeps the case of an Authorization header the request already has", %{
    tenant_id: tenant_id
  } do
    Stub.stub(fn _req -> Stub.json(%{"access_token" => "tok-2", "expires_in" => 3600}) end)

    assert {:cont, request, extras} =
             authorize(
               request("erp.example.test", %{"authorization" => "Basic old"}),
               %{},
               context(tenant_id)
             )

    assert request.headers == %{"authorization" => "Bearer tok-2"}
    # Redaction compares names in any case (`DataRedactor`).
    assert extras.directives.redact_headers == ["Authorization"]
  end

  test "a host no profile applies to fails with auth_failed", %{tenant_id: tenant_id} do
    assert {:error, "auth_failed", message} =
             authorize(request("other.example.test"), %{}, context(tenant_id))

    assert message == "no enabled auth profile applies to https://other.example.test:443"
  end

  test "a token that cannot be fetched fails with auth_failed, naming the profile", %{
    tenant_id: tenant_id
  } do
    Stub.stub(fn _req ->
      {:ok, %{status: 401, headers: [], body: ~s({"error":"invalid_client"})}}
    end)

    # The failed fetch's time is outbound time too.
    assert {:error, "auth_failed", message, %{outbound_us: _time}} =
             authorize(request("erp.example.test"), %{}, context(tenant_id))

    assert message =~ ~s(no token from auth profile "ERP")
    refute message =~ "s3cret"
  end

  test "in the preview it names the profile and fetches no token", %{tenant_id: tenant_id} do
    Stub.stub(fn _req -> flunk("the preview fetched a token") end)

    assert {:cont, request, extras} =
             authorize(
               request("erp.example.test"),
               %{},
               Map.put(context(tenant_id), :dry_run?, true)
             )

    assert request.headers["Authorization"] == ~s{(token of auth profile "ERP")}
    assert extras.summary == %{auth_profile: "ERP"}
    # A preview sends nothing, so there is nothing to renew.
    refute Map.has_key?(extras.directives, :authorization_renewal)
  end

  describe "a request to the profile's token URL" do
    # The proxy fetches the token through itself, so with the token endpoint
    # on the API's host the fetch meets this step: it waited for itself.
    defp token_request(host, path, headers) do
      %{request(host, headers) | method: "POST", path: path, url: "https://#{host}#{path}"}
    end

    test "goes on as it came and fetches no token", %{tenant_id: tenant_id} do
      Stub.stub(fn _req -> flunk("the token request fetched a token") end)
      basic = %{"authorization" => "Basic ZGVtbzpzM2NyZXQ="}
      request = token_request("erp.example.test", "/token", basic)

      assert {:cont, ^request, extras} = authorize(request, %{}, context(tenant_id))
      assert extras == %{summary: %{auth_profile: "ERP", token_request: true}, writes: []}
    end

    test "is told by scheme, host, port and path, case aside", %{tenant_id: tenant_id} do
      Stub.stub(fn _req -> flunk("the token request fetched a token") end)

      request =
        "ERP.example.test"
        |> token_request("/token", %{})
        |> Map.put(:scheme, "HTTPS")

      assert {:cont, ^request, _extras} = authorize(request, %{}, context(tenant_id))
    end

    test "another path on the host gets the token", %{tenant_id: tenant_id} do
      Stub.stub(fn _req -> Stub.json(%{"access_token" => "tok-p", "expires_in" => 3600}) end)

      assert {:cont, request, _extras} =
               authorize(
                 token_request("erp.example.test", "/token/other", %{}),
                 %{},
                 context(tenant_id)
               )

      assert request.headers["Authorization"] == "Bearer tok-p"
    end

    test "a token URL with a variable resolves it from global variables", %{
      tenant_id: tenant_id,
      profile: profile
    } do
      Stub.stub(fn _req -> flunk("the token request fetched a token") end)

      AlterneraProxy.Testing.Variable
      |> Ash.Changeset.for_create(
        :create,
        %{key: "IDP_HOST", value: "erp.example.test", is_global: true},
        tenant: tenant_id
      )
      |> Ash.create!(tenant: tenant_id, authorize?: false)

      profile
      |> Ash.Changeset.for_update(:update, %{token_url: "https://{{IDP_HOST}}/realm/token"})
      |> Ash.update!(tenant: tenant_id, authorize?: false)

      AuthHostMatcher.invalidate(tenant_id)
      request = token_request("erp.example.test", "/realm/token", %{})

      assert {:cont, ^request, _extras} = authorize(request, %{}, context(tenant_id))
    end
  end

  test "on a reverse site it uses the site's upstream, not the public host", %{
    tenant_id: tenant_id
  } do
    Stub.stub(fn _req -> Stub.json(%{"access_token" => "tok-r", "expires_in" => 3600}) end)

    reverse =
      "public.example.test"
      |> request()
      |> Map.put(:upstream_url, "https://erp.example.test:443/")

    assert {:cont, request, _extras} = authorize(reverse, %{}, context(tenant_id))
    assert request.headers["Authorization"] == "Bearer tok-r"
  end

  test "an IPv6 host is written in brackets in the message", %{tenant_id: tenant_id} do
    assert {:error, "auth_failed", message} =
             authorize(
               %{headers: %{}, url: "https://[::1]:8443/x"},
               %{},
               context(tenant_id)
             )

    assert message == "no enabled auth profile applies to https://[::1]:8443"
  end

  test "a request with no tenant says so" do
    assert {:error, "auth_failed", message} =
             authorize(request("erp.example.test"), %{}, context(nil))

    assert message == "the request belongs to no tenant, so no auth profile applies"
  end
end
