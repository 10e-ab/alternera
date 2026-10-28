defmodule AlterneraProxy.DataRedactorScopeTest do
  @moduledoc """
  A redaction scope is the tenant's lists (when its redaction is on) plus
  what a pipeline's Configuration step adds (always), per body side. Every
  `DataRedactor` entry point takes a scope where it takes a tenant id, and
  a tenant id still means the tenant's settings alone.
  """
  use AlterneraProxy.DataCase, async: true
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.DataRedactor
  alias AlterneraProxy.DataRedactor.Scope

  @marker DataRedactor.redacted_value()

  setup do
    tenant =
      create_tenant(%{
        redaction_enabled: false,
        redact_headers: ["authorization"],
        redact_query_params: ["token"],
        redact_body_patterns: ["tenant=\\w+"]
      })

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    {:ok, tenant: tenant}
  end

  @directives %{
    redact_headers: ["x-api-key"],
    redact_query_params: ["sig"],
    redact_request_body: ["req=\\w+"],
    redact_response_body: ["resp=\\w+"]
  }

  describe "scope/2" do
    test "the tenant switch off and no directives is an empty scope", %{tenant: tenant} do
      assert %Scope{
               tenant_id: tenant_id,
               headers: [],
               query_params: [],
               request_body: [],
               response_body: []
             } = DataRedactor.scope(tenant.id, %{})

      assert tenant_id == tenant.id
      assert Scope.empty?(DataRedactor.scope(tenant.id, %{}))
    end

    test "the tenant switch on gives its lists, body patterns on both sides", %{tenant: tenant} do
      update_tenant_and_sync(tenant, %{redaction_enabled: true})

      assert %Scope{
               headers: ["authorization"],
               query_params: ["token"],
               request_body: ["tenant=\\w+"],
               response_body: ["tenant=\\w+"]
             } = DataRedactor.scope(tenant.id, %{})
    end

    test "a pipeline's lists apply with the tenant switch off", %{tenant: tenant} do
      assert %Scope{
               headers: ["x-api-key"],
               query_params: ["sig"],
               request_body: ["req=\\w+"],
               response_body: ["resp=\\w+"]
             } = DataRedactor.scope(tenant.id, @directives)
    end

    test "and are added to the tenant's when it is on", %{tenant: tenant} do
      update_tenant_and_sync(tenant, %{redaction_enabled: true})

      assert %Scope{
               headers: ["authorization", "x-api-key"],
               query_params: ["token", "sig"],
               request_body: ["tenant=\\w+", "req=\\w+"],
               response_body: ["tenant=\\w+", "resp=\\w+"]
             } = DataRedactor.scope(tenant.id, @directives)
    end

    test "a scope passed in is returned as it is", %{tenant: tenant} do
      scope = DataRedactor.scope(tenant.id, @directives)
      assert DataRedactor.scope(scope) == scope
    end
  end

  describe "the entry points take a scope" do
    setup %{tenant: tenant}, do: {:ok, scope: DataRedactor.scope(tenant.id, @directives)}

    test "headers, case-insensitively", %{scope: scope} do
      assert DataRedactor.redact_headers(
               %{"X-Api-Key" => "k", "authorization" => "a"},
               scope
             ) == %{"X-Api-Key" => @marker, "authorization" => "a"}
    end

    test "query params, the URL's query and URLs in a summary", %{scope: scope} do
      assert DataRedactor.redact_query_params(%{"sig" => "s", "q" => "1"}, scope) ==
               %{"sig" => @marker, "q" => "1"}

      url = DataRedactor.redact_url_query("https://a.test/p?sig=s&q=1", scope)
      assert url =~ "q=1"
      refute url =~ "sig=s"

      assert %{calls: [%{url: called}]} =
               DataRedactor.redact_url_queries(%{calls: [%{url: "https://a.test/?sig=s"}]}, scope)

      refute called =~ "sig=s"
    end

    test "a body by side, or both sides when the side is not known", %{scope: scope} do
      body = "req=one resp=two"

      assert DataRedactor.redact_body(body, scope, :request) == "req=#{@marker} resp=two"
      assert DataRedactor.redact_body(body, scope, :response) == "req=one resp=#{@marker}"
      assert DataRedactor.redact_body(body, scope) == "req=#{@marker} resp=#{@marker}"
    end

    test "a tenant id still means the tenant's settings alone", %{tenant: tenant} do
      headers = %{"authorization" => "a", "x-api-key" => "k"}
      assert DataRedactor.redact_headers(headers, tenant.id) == headers

      update_tenant_and_sync(tenant, %{redaction_enabled: true})

      assert DataRedactor.redact_headers(headers, tenant.id) ==
               %{"authorization" => @marker, "x-api-key" => "k"}

      assert DataRedactor.redact_body("tenant=x req=y", tenant.id, :request) ==
               "tenant=#{@marker} req=y"
    end
  end

  describe "Scope.active?/2" do
    test "names whether a body side has any pattern", %{tenant: tenant} do
      scope = DataRedactor.scope(tenant.id, %{redact_request_body: ["x"]})
      assert Scope.active?(scope, :request)
      refute Scope.active?(scope, :response)
    end
  end
end
