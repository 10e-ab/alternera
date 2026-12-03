defmodule AlterneraProxy.Mcp.ReverseProxyToolsTest do
  @moduledoc """
  Happy-path MCP tests for the feature-026 reverse-proxy tools (T028), per
  `specs/026-reverse-proxy-support/contracts/reverse_sites_api.md` and
  `contracts/server_certificates_api.md`:

  - `create_reverse_site` creates a tenant-scoped site with claimed hostnames.
  - `upload_server_certificate` returns metadata only — never key material.
  - `update_tenant_reverse_proxy` flips the tenant setting via the
    `:update_reverse_proxy` action.

  MCP tools are plain Ash generic actions authorized by
  `AlterneraProxy.Checks.ApiKeyRole` (actor-metadata role check), so a
  lightweight plain-map actor is sufficient — same approach as
  `AlterneraProxy.Mcp.AuthProfileToolsTest`. `async: false` because the
  licensing override lives in the (global) application env.
  """
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Mcp.ReverseProxyTools
  alias AlterneraProxy.Mcp.SettingsTools
  alias AlterneraProxy.Proxy.ReverseSite
  alias AlterneraProxy.ReverseProxyTestHelpers
  alias AlterneraProxy.SSL.ServerCertificate
  alias AlterneraProxy.SSL.TenantCaProvisioner
  alias AlterneraProxy.TestHelpers

  setup do
    ReverseProxyTestHelpers.put_reverse_proxy_feature(true)
    tenant = TestHelpers.create_tenant()
    {:ok, tenant: tenant}
  end

  defp actor(tenant, role), do: TestHelpers.member_with_key(tenant, role)

  defp run(resource, action, args, tenant, role) do
    resource
    |> Ash.ActionInput.for_action(action, args, actor: actor(tenant, role), tenant: tenant.id)
    |> Ash.run_action()
  end

  describe "max_concurrent_connections" do
    defp site_args(extra) do
      Map.merge(
        %{
          name: "mcp-cap-#{System.unique_integer([:positive])}",
          hostnames: [ReverseProxyTestHelpers.unique_hostname("mcp")],
          upstream_scheme: :http,
          upstream_host: "127.0.0.1",
          upstream_port: 8080
        },
        extra
      )
    end

    test "create sets it, reads show it, update changes and clears it", %{tenant: tenant} do
      assert {:ok, created} =
               run(
                 ReverseProxyTools,
                 :create_reverse_site,
                 site_args(%{max_concurrent_connections: 7}),
                 tenant,
                 :tenant_admin
               )

      assert created.max_concurrent_connections == 7

      assert {:ok, updated} =
               run(
                 ReverseProxyTools,
                 :update_reverse_site,
                 %{reverse_site_id: created.id, max_concurrent_connections: 9},
                 tenant,
                 :tenant_admin
               )

      assert updated.max_concurrent_connections == 9

      assert {:ok, same} =
               run(
                 ReverseProxyTools,
                 :update_reverse_site,
                 %{reverse_site_id: created.id, name: "renamed"},
                 tenant,
                 :tenant_admin
               )

      assert same.max_concurrent_connections == 9

      assert {:ok, cleared} =
               run(
                 ReverseProxyTools,
                 :update_reverse_site,
                 %{reverse_site_id: created.id, max_concurrent_connections: nil},
                 tenant,
                 :tenant_admin
               )

      assert cleared.max_concurrent_connections == nil

      assert {:ok, got} =
               run(
                 ReverseProxyTools,
                 :get_reverse_site,
                 %{reverse_site_id: created.id},
                 tenant,
                 :tenant_admin
               )

      assert Map.fetch!(got, :max_concurrent_connections) == nil
    end

    test "a value below 1 is refused", %{tenant: tenant} do
      assert {:error, _} =
               run(
                 ReverseProxyTools,
                 :create_reverse_site,
                 site_args(%{max_concurrent_connections: 0}),
                 tenant,
                 :tenant_admin
               )
    end
  end

  describe "upstream_pool_size" do
    test "create sets it, update changes it, a null goes back to the default", %{tenant: tenant} do
      assert {:ok, created} =
               run(
                 ReverseProxyTools,
                 :create_reverse_site,
                 site_args(%{upstream_pool_size: 128}),
                 tenant,
                 :tenant_admin
               )

      assert created.upstream_pool_size == 128

      assert {:ok, %{upstream_pool_size: 128}} =
               run(
                 ReverseProxyTools,
                 :update_reverse_site,
                 %{reverse_site_id: created.id, name: "renamed"},
                 tenant,
                 :tenant_admin
               )

      assert {:ok, %{upstream_pool_size: 256}} =
               run(
                 ReverseProxyTools,
                 :update_reverse_site,
                 %{reverse_site_id: created.id, upstream_pool_size: 256},
                 tenant,
                 :tenant_admin
               )

      assert {:ok, %{upstream_pool_size: nil}} =
               run(
                 ReverseProxyTools,
                 :update_reverse_site,
                 %{reverse_site_id: created.id, upstream_pool_size: nil},
                 tenant,
                 :tenant_admin
               )
    end

    test "upstream_http2_connections: create sets it, a null goes back to the tenant's", %{
      tenant: tenant
    } do
      assert {:ok, %{upstream_http2_connections: 4} = created} =
               run(
                 ReverseProxyTools,
                 :create_reverse_site,
                 site_args(%{upstream_http2_connections: 4}),
                 tenant,
                 :tenant_admin
               )

      assert {:ok, %{upstream_http2_connections: 4}} =
               run(
                 ReverseProxyTools,
                 :update_reverse_site,
                 %{reverse_site_id: created.id, name: "renamed"},
                 tenant,
                 :tenant_admin
               )

      assert {:ok, %{upstream_http2_connections: nil}} =
               run(
                 ReverseProxyTools,
                 :update_reverse_site,
                 %{reverse_site_id: created.id, upstream_http2_connections: nil},
                 tenant,
                 :tenant_admin
               )

      assert {:error, _} =
               run(
                 ReverseProxyTools,
                 :create_reverse_site,
                 site_args(%{upstream_http2_connections: 51}),
                 tenant,
                 :tenant_admin
               )
    end

    test "a value outside 1 to 1024 is refused", %{tenant: tenant} do
      for size <- [0, 1_025] do
        assert {:error, _} =
                 run(
                   ReverseProxyTools,
                   :create_reverse_site,
                   site_args(%{upstream_pool_size: size}),
                   tenant,
                   :tenant_admin
                 )
      end
    end
  end

  describe "sign_in and api_key_header" do
    defp sign_in_site_args(extra) do
      Map.merge(
        %{
          name: "mcp-sign-in-#{System.unique_integer([:positive])}",
          hostnames: [ReverseProxyTestHelpers.unique_hostname("mcp-sign-in")],
          upstream_scheme: :http,
          upstream_host: "127.0.0.1",
          upstream_port: 8080
        },
        extra
      )
    end

    # The override lives in this test process; the tools run in it too.
    defp put_client_auth(enabled?) do
      features = Map.new(AlterneraProxy.Licensing.configured_features())

      AlterneraProxy.Licensing.put_test_override(
        :features,
        features |> Map.put(:client_auth, enabled?) |> Map.put(:reverse_proxy, true)
      )
    end

    test "create and update set them under the licence, reads show them", %{tenant: tenant} do
      put_client_auth(true)

      assert {:ok, created} =
               run(
                 ReverseProxyTools,
                 :create_reverse_site,
                 sign_in_site_args(%{sign_in: :required, api_key_header: "x-api-key"}),
                 tenant,
                 :tenant_admin
               )

      assert %{sign_in: :required, api_key_header: "x-api-key"} = created

      assert {:ok, updated} =
               run(
                 ReverseProxyTools,
                 :update_reverse_site,
                 %{reverse_site_id: created.id, sign_in: "optional", api_key_header: ""},
                 tenant,
                 :tenant_admin
               )

      assert %{sign_in: :optional, api_key_header: nil} = updated

      assert {:ok, got} =
               run(
                 ReverseProxyTools,
                 :get_reverse_site,
                 %{reverse_site_id: created.id},
                 tenant,
                 :tenant_admin
               )

      assert %{sign_in: :optional, api_key_header: nil} = got
    end

    test "without the licence a non-default value is refused", %{tenant: tenant} do
      put_client_auth(false)

      assert {:error, error} =
               run(
                 ReverseProxyTools,
                 :create_reverse_site,
                 sign_in_site_args(%{sign_in: :required}),
                 tenant,
                 :tenant_admin
               )

      assert Exception.message(error) =~ "feature_not_licensed"

      assert {:ok, site} =
               run(
                 ReverseProxyTools,
                 :create_reverse_site,
                 sign_in_site_args(%{sign_in: :open}),
                 tenant,
                 :tenant_admin
               )

      assert {:error, error} =
               run(
                 ReverseProxyTools,
                 :update_reverse_site,
                 %{reverse_site_id: site.id, api_key_header: "x-api-key"},
                 tenant,
                 :tenant_admin
               )

      assert Exception.message(error) =~ "feature_not_licensed"

      assert Ash.get!(ReverseSite, site.id, tenant: tenant.id, authorize?: false).api_key_header ==
               nil
    end

    test "without the licence going back to open stays free, and so does resending the stored value",
         %{tenant: tenant} do
      put_client_auth(true)

      {:ok, site} =
        run(
          ReverseProxyTools,
          :create_reverse_site,
          sign_in_site_args(%{sign_in: :required, api_key_header: "x-api-key"}),
          tenant,
          :tenant_admin
        )

      put_client_auth(false)

      assert {:ok, %{sign_in: :required}} =
               run(
                 ReverseProxyTools,
                 :update_reverse_site,
                 %{reverse_site_id: site.id, sign_in: :required, name: "renamed"},
                 tenant,
                 :tenant_admin
               )

      assert {:ok, reverted} =
               run(
                 ReverseProxyTools,
                 :update_reverse_site,
                 %{reverse_site_id: site.id, sign_in: :open, api_key_header: nil},
                 tenant,
                 :tenant_admin
               )

      assert %{sign_in: :open, api_key_header: nil} = reverted
    end
  end

  describe "create_reverse_site" do
    test "tenant_admin creates a site with claimed hostnames", %{tenant: tenant} do
      hostname = ReverseProxyTestHelpers.unique_hostname("mcp")

      assert {:ok, result} =
               run(
                 ReverseProxyTools,
                 :create_reverse_site,
                 %{
                   name: "mcp-site",
                   hostnames: [hostname],
                   upstream_scheme: :http,
                   upstream_host: "127.0.0.1",
                   upstream_port: 8080
                 },
                 tenant,
                 :tenant_admin
               )

      assert result.name == "mcp-site"
      assert result.enabled == true
      assert result.hostnames == [hostname]
      assert result.upstream_scheme == :http
      assert result.upstream_host == "127.0.0.1"
      assert result.upstream_port == 8080
      assert result.host_header_policy == :preserve
      assert result.forward_headers == true
      assert result.server_certificate_id == nil

      assert {:ok, _site} =
               Ash.get(ReverseSite, result.id, tenant: tenant.id, authorize?: false)
    end

    test "an upstream the reverse door would not dial is refused in words", %{tenant: tenant} do
      assert {:error, error} =
               run(
                 ReverseProxyTools,
                 :create_reverse_site,
                 %{
                   name: "mcp-private-upstream",
                   hostnames: [ReverseProxyTestHelpers.unique_hostname("mcp")],
                   upstream_scheme: :http,
                   upstream_host: "10.0.0.5",
                   upstream_port: 8080
                 },
                 tenant,
                 :tenant_admin
               )

      message = Exception.message(error)
      assert message =~ "is a loopback, private or reserved address"
      assert message =~ "SSRF_CONNECT_ALLOWLIST"
      refute message =~ "%Ash.Error"
    end
  end

  describe "an answer-only site (no upstream)" do
    defp answer_only_args do
      %{
        name: "mcp-answer-only-#{System.unique_integer([:positive])}",
        hostnames: [ReverseProxyTestHelpers.unique_hostname("mcp")]
      }
    end

    test "create without an upstream", %{tenant: tenant} do
      assert {:ok, created} =
               run(
                 ReverseProxyTools,
                 :create_reverse_site,
                 answer_only_args(),
                 tenant,
                 :tenant_admin
               )

      assert created.answer_only == true

      assert {created.upstream_scheme, created.upstream_host, created.upstream_port} ==
               {nil, nil, nil}
    end

    test "a partial upstream is refused in words", %{tenant: tenant} do
      assert {:error, error} =
               run(
                 ReverseProxyTools,
                 :create_reverse_site,
                 Map.put(answer_only_args(), :upstream_host, "origin.example"),
                 tenant,
                 :tenant_admin
               )

      assert Exception.message(error) =~ "scheme, host and port together"
    end

    test "update with upstream_host: null removes the upstream; scheme, host and port add it",
         %{tenant: tenant} do
      upstream = %{upstream_scheme: :https, upstream_host: "origin.example", upstream_port: 443}

      assert {:ok, created} =
               run(
                 ReverseProxyTools,
                 :create_reverse_site,
                 Map.merge(answer_only_args(), upstream),
                 tenant,
                 :tenant_admin
               )

      assert created.answer_only == false

      assert {:ok, cleared} =
               run(
                 ReverseProxyTools,
                 :update_reverse_site,
                 %{reverse_site_id: created.id, upstream_host: nil},
                 tenant,
                 :tenant_admin
               )

      assert cleared.answer_only == true
      assert cleared.upstream_scheme == nil
      assert cleared.upstream_port == nil

      assert {:ok, restored} =
               run(
                 ReverseProxyTools,
                 :update_reverse_site,
                 Map.put(upstream, :reverse_site_id, created.id),
                 tenant,
                 :tenant_admin
               )

      assert restored.upstream_host == "origin.example"
      assert restored.answer_only == false
    end
  end

  describe "upload_server_certificate" do
    test "tenant_admin uploads a certificate; response is metadata only", %{tenant: tenant} do
      hostname = ReverseProxyTestHelpers.unique_hostname("cert")
      fixture = ReverseProxyTestHelpers.generate_self_signed_cert(hostname)

      assert {:ok, result} =
               run(
                 ReverseProxyTools,
                 :upload_server_certificate,
                 %{
                   name: "mcp-cert",
                   cert_pem: fixture.cert_pem,
                   key_pem: fixture.key_pem
                 },
                 tenant,
                 :tenant_admin
               )

      assert result.name == "mcp-cert"
      assert result.source == :uploaded
      assert hostname in result.subjects
      # ServerCertificate stores the fingerprint as colon-separated uppercase
      # hex; the fixture helper yields bare lowercase hex — compare normalized.
      assert String.downcase(String.replace(result.fingerprint_sha256, ":", "")) ==
               fixture.fingerprint_sha256

      assert %DateTime{} = result.not_before
      assert %DateTime{} = result.not_after

      # Never any key material — or even the cert PEM — in the response.
      refute Map.has_key?(result, :key_pem)
      refute Map.has_key?(result, :key_pem_encrypted)
      refute Map.has_key?(result, :cert_pem)
      refute inspect(result) =~ "PRIVATE KEY"

      assert {:ok, _cert} =
               Ash.get(ServerCertificate, result.id, tenant: tenant.id, authorize?: false)
    end
  end

  describe "generate_server_certificate" do
    test "tenant_admin mints a certificate from the tenant CA; metadata only", %{tenant: tenant} do
      # The tenant-create CA hook is a no-op under the SQL sandbox, so the
      # active CA is provisioned explicitly here.
      assert {:ok, _ca} =
               TenantCaProvisioner.provision_default_ca(tenant.id, tenant.name)

      hostname = ReverseProxyTestHelpers.unique_hostname("gen")

      assert {:ok, result} =
               run(
                 ReverseProxyTools,
                 :generate_server_certificate,
                 %{
                   name: "mcp-generated-cert",
                   subjects: [hostname],
                   validity_days: 30
                 },
                 tenant,
                 :tenant_admin
               )

      assert result.name == "mcp-generated-cert"
      assert result.source == :tenant_ca
      assert hostname in result.subjects
      assert %DateTime{} = result.not_before
      assert %DateTime{} = result.not_after
      assert is_binary(result.fingerprint_sha256)

      # Never any key material — or even the cert PEM — in the response.
      refute Map.has_key?(result, :key_pem)
      refute Map.has_key?(result, :key_pem_encrypted)
      refute Map.has_key?(result, :cert_pem)
      refute inspect(result) =~ "PRIVATE KEY"

      assert {:ok, _cert} =
               Ash.get(ServerCertificate, result.id, tenant: tenant.id, authorize?: false)
    end
  end

  describe "update_tenant_reverse_proxy" do
    test "tenant_admin enables reverse proxy and sets the site limit", %{tenant: tenant} do
      assert {:ok, result} =
               run(
                 SettingsTools,
                 :update_tenant_reverse_proxy,
                 %{reverse_proxy_enabled: true, max_reverse_sites: 5},
                 tenant,
                 :tenant_admin
               )

      assert result.id == tenant.id

      reloaded =
        Ash.get!(AlterneraProxy.Accounts.Tenant, tenant.id, authorize?: false)

      assert reloaded.reverse_proxy_enabled == true
      assert reloaded.max_reverse_sites == 5
    end
  end

  describe "the tenant's own switch" do
    test "list and create say when the tenant serves no site, and stop once it does",
         %{tenant: tenant} do
      {:ok, _} =
        run(
          SettingsTools,
          :update_tenant_reverse_proxy,
          %{reverse_proxy_enabled: false},
          tenant,
          :tenant_admin
        )

      assert {:ok, off} = run(ReverseProxyTools, :list_reverse_sites, %{}, tenant, :tenant_admin)
      assert off.reverse_proxy_enabled == false
      assert off.note =~ "no site is served (a request gets 421)"

      assert {:ok, created} =
               run(ReverseProxyTools, :create_reverse_site, site_args(%{}), tenant, :tenant_admin)

      assert created.enabled == true
      assert created.note =~ "update_tenant_reverse_proxy"

      {:ok, _} =
        run(
          SettingsTools,
          :update_tenant_reverse_proxy,
          %{reverse_proxy_enabled: true},
          tenant,
          :tenant_admin
        )

      assert {:ok, on} = run(ReverseProxyTools, :list_reverse_sites, %{}, tenant, :tenant_admin)
      assert on.reverse_proxy_enabled == true
      refute Map.has_key?(on, :note)

      assert {:ok, updated} =
               run(
                 ReverseProxyTools,
                 :update_reverse_site,
                 %{reverse_site_id: created.id, max_concurrent_connections: 3},
                 tenant,
                 :tenant_admin
               )

      refute Map.has_key?(updated, :note)
    end
  end
end
