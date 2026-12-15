defmodule Alternera.Integration.ReverseProxyClientCertTest do
  @moduledoc """
  A reverse site that asks for client certificates (F20 of the Alternera
  Store simulation): the TLS listener verifies the chain against the
  site's client CA bundle, refuses what does not verify, and hands the
  verified identity to the site's pipelines as `${client_cert.*}`.
  """

  # async: false — shared-mode sandbox so listener/recorder processes can reach
  # Repo + TrafficRepo, and the site cache and TLS listener are global.
  use Alternera.DataCase, async: false

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.ReverseProxyTestHelpers

  alias Alternera.Pipelines
  alias Alternera.Proxy.SiteCache
  alias Alternera.Repo
  alias X509.Certificate.Extension

  @moduletag :integration
  @moduletag :reverse_proxy

  setup do
    upstream = start_upstream!()
    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    host = unique_hostname("mtls")
    {certificate, _fixture} = create_server_certificate!(tenant, hostname: host)

    ca = new_ca("Partner CA")
    client = issue(ca, "/O=Acme/CN=orders", ["orders.acme.test"])

    site =
      create_reverse_site!(tenant,
        hostname: host,
        upstream_port: upstream.port,
        server_certificate_id: certificate.id
      )

    %{
      upstream: upstream,
      tls_port: listeners.tls_port,
      http_port: listeners.http_port,
      tenant: tenant,
      host: host,
      site: site,
      ca: ca,
      client: client
    }
  end

  describe "client_certificate: :required" do
    setup ctx do
      update_reverse_site!(ctx.site, %{client_certificate: :required, client_ca_pem: ctx.ca.pem})
      :ok
    end

    test "a certificate from the bundle's CA gets through", ctx do
      assert {:ok, response} = request(ctx, ctx.client)
      assert response.status == 200
    end

    test "a client without a certificate is refused in the handshake", ctx do
      assert {:error, _reason} = request(ctx, nil)
      assert upstream_requests(ctx.upstream) == []
    end

    # F42: the plain listener has no handshake to ask for a certificate in,
    # so it must not serve the site at all.
    @tag capture_log: true
    test "the plain listener refuses the site with 421", ctx do
      assert {:ok, response} = plain_request(ctx)
      assert response.status == 421
      assert upstream_requests(ctx.upstream) == []
    end

    test "a certificate from another CA is refused in the handshake", ctx do
      stranger = issue(new_ca("Other CA"), "/CN=stranger", [])
      assert {:error, _reason} = request(ctx, stranger)
      assert upstream_requests(ctx.upstream) == []
    end

    # The listener sets no `signature_algs_cert`, so a client certificate
    # is checked against the SHA-1-free handshake schemes (see the NOTE in
    # `ReverseProxy.Listener.do_continue_handshake/6`).
    test "a SHA-1-signed certificate from the bundle's CA is refused", ctx do
      sha1 = issue(ctx.ca, "/O=Acme/CN=legacy", [], hash: :sha)
      assert {:error, _reason} = request(ctx, sha1)
      assert upstream_requests(ctx.upstream) == []
    end

    @tag capture_log: true
    test "a bundle with no certificate fails closed", ctx do
      # A row written past the validation, as an import or a hand edit could.
      Repo.query!(
        "UPDATE reverse_sites SET client_ca_pem = 'not a pem' WHERE id = $1",
        [Ecto.UUID.dump!(ctx.site.id)]
      )

      :ok = SiteCache.refresh()

      assert {:error, _reason} = request(ctx, nil)
      assert {:error, _reason} = request(ctx, ctx.client)
      assert upstream_requests(ctx.upstream) == []
    end

    test "the pipeline reads the verified identity", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "client identity",
        host_pattern: ctx.host,
        enabled: true,
        priority: 10,
        request_transformations: [
          %{
            "type" => "headers",
            "add" => %{
              "X-Client-CN" => "${client_cert.common_name}",
              "X-Client-Subject" => "${client_cert.subject}",
              "X-Client-SANs" => "${client_cert.sans}",
              "X-Client-Fingerprint" => "${client_cert.fingerprint}"
            }
          }
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)

      assert {:ok, %{status: 200}} = request(ctx, ctx.client)
      assert [raw] = upstream_requests(ctx.upstream)
      {_line, headers} = parse_h1_head(raw)
      assert header_value(headers, "x-client-cn") == "orders"
      assert header_value(headers, "x-client-subject") == "O=Acme,CN=orders"
      assert header_value(headers, "x-client-sans") == "orders.acme.test"

      assert header_value(headers, "x-client-fingerprint") ==
               :sha256 |> :crypto.hash(ctx.client.der) |> Base.encode16(case: :lower)
    end
  end

  describe "client_certificate: :optional" do
    setup ctx do
      update_reverse_site!(ctx.site, %{client_certificate: :optional, client_ca_pem: ctx.ca.pem})

      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "client identity",
        host_pattern: ctx.host,
        enabled: true,
        priority: 10,
        request_transformations: [
          %{"type" => "headers", "add" => %{"X-Client-CN" => "[${client_cert.common_name}]"}}
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)
      :ok
    end

    test "a client without a certificate gets through with no identity", ctx do
      assert {:ok, %{status: 200}} = request(ctx, nil)
      assert [raw] = upstream_requests(ctx.upstream)
      assert header_value(elem(parse_h1_head(raw), 1), "x-client-cn") == "[]"
    end

    test "nothing the client sends sets the identity", ctx do
      # The headers proxies in front of a backend commonly pass a
      # certificate in; the pipeline's own X-Client-CN is not among them.
      forged = [
        {"Client-Cert", "CN=orders"},
        {"X-SSL-Client-S-DN", "CN=orders"},
        {"X-Client-Cert", "CN=orders"}
      ]

      assert {:ok, %{status: 200}} = request(ctx, nil, headers: forged)
      assert [raw] = upstream_requests(ctx.upstream)
      assert header_value(elem(parse_h1_head(raw), 1), "x-client-cn") == "[]"
    end

    test "a client with one gets through with its identity", ctx do
      assert {:ok, %{status: 200}} = request(ctx, ctx.client)
      assert [raw] = upstream_requests(ctx.upstream)
      assert header_value(elem(parse_h1_head(raw), 1), "x-client-cn") == "[orders]"
    end

    test "the plain listener serves it with no identity", ctx do
      assert {:ok, %{status: 200}} = plain_request(ctx)
      assert [raw] = upstream_requests(ctx.upstream)
      assert header_value(elem(parse_h1_head(raw), 1), "x-client-cn") == "[]"
    end

    test "a certificate that does not verify is still refused", ctx do
      stranger = issue(new_ca("Other CA"), "/CN=stranger", [])
      assert {:error, _reason} = request(ctx, stranger)
    end
  end

  describe "client_certificate: :off" do
    test "a client certificate is neither asked for nor read", ctx do
      assert {:ok, %{status: 200}} = request(ctx, nil)
    end

    test "the plain listener still serves the site", ctx do
      assert {:ok, %{status: 200}} = plain_request(ctx)
    end
  end

  describe "validation" do
    test "a mode other than off needs a bundle with a certificate", ctx do
      assert_raise Ash.Error.Invalid, ~r/client CA bundle/, fn ->
        update_reverse_site!(ctx.site, %{
          client_certificate: :required,
          client_ca_pem: "not a pem"
        })
      end
    end

    test "a mode other than off needs a server certificate", ctx do
      site =
        create_reverse_site!(ctx.tenant, hostname: unique_hostname("plain"), upstream_port: 1)

      assert_raise Ash.Error.Invalid, ~r/only over TLS/, fn ->
        update_reverse_site!(site, %{client_certificate: :optional, client_ca_pem: ctx.ca.pem})
      end
    end
  end

  defp request(ctx, client, opts \\ []) do
    ssl =
      case client do
        nil -> []
        %{der: der, key: key} -> [cert: der, key: {:ECPrivateKey, X509.PrivateKey.to_der(key)}]
      end

    tls_h1_request(
      ctx.tls_port,
      [sni: ctx.host, host: ctx.host, path: "/", ssl: ssl] ++ opts
    )
  end

  defp plain_request(ctx) do
    h1_request(ctx.http_port, "GET", "/", [{"Host", ctx.host}])
  end

  defp new_ca(name) do
    key = X509.PrivateKey.new_ec(:secp256r1)
    cert = X509.Certificate.self_signed(key, "/CN=#{name}", template: :root_ca)
    %{key: key, cert: cert, pem: X509.Certificate.to_pem(cert)}
  end

  defp issue(ca, subject, dns_names, opts \\ []) do
    key = X509.PrivateKey.new_ec(:secp256r1)

    extensions =
      if dns_names == [],
        do: [],
        else: [subject_alt_name: Extension.subject_alt_name(dns_names)]

    cert =
      key
      |> X509.PublicKey.derive()
      |> X509.Certificate.new(subject, ca.cert, ca.key, [extensions: extensions] ++ opts)

    %{key: key, der: X509.Certificate.to_der(cert)}
  end
end
