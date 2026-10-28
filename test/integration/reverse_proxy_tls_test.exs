defmodule AlterneraProxy.Integration.ReverseProxyTlsTest do
  @moduledoc """
  T009 — TLS/SNI/ALPN reverse ingress, per
  `specs/026-reverse-proxy-support/contracts/ingress_behavior.md`.

  TDD: written BEFORE the TLS listener / ServerCertificate resource exist;
  setup fails on the missing Ash resources until T014+/T024 land — the
  expected failing state.

  Handshake-abort tests first prove the TLS port is live with a KNOWN SNI so
  that `{:error, ...}` for the unknown/absent-SNI case can never be satisfied
  by a dead listener (`:econnrefused`).
  """

  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.ReverseProxyTestHelpers

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.RawTlsHello
  alias AlterneraProxy.ReverseProxy.SiteCache

  @moduletag :integration
  @moduletag :reverse_proxy

  setup do
    upstream = start_upstream!()
    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    host = unique_hostname("tls-a")
    cert_fixture = generate_self_signed_cert(host)
    {certificate, ^cert_fixture} = create_server_certificate!(tenant, cert: cert_fixture)

    site =
      create_reverse_site!(tenant,
        hostname: host,
        upstream_port: upstream.port,
        server_certificate_id: certificate.id
      )

    %{
      upstream: upstream,
      tls_port: listeners.tls_port,
      tenant: tenant,
      host: host,
      site: site,
      certificate: certificate,
      cert_fixture: cert_fixture
    }
  end

  describe "SNI certificate selection" do
    test "handshake with a known SNI serves that site's uploaded certificate", ctx do
      assert {:ok, client} = open_tls_client(ctx.tls_port, sni: ctx.host)
      assert peer_cert_sha256(client) == ctx.cert_fixture.fingerprint_sha256
      close_client(client)
    end

    test "unknown SNI aborts the handshake and no certificate is served", ctx do
      # Baseline: the port is live and serving for the known SNI, so the
      # failure below cannot be a dead listener.
      assert {:ok, baseline} = open_tls_client(ctx.tls_port, sni: ctx.host)
      close_client(baseline)

      # :ssl.connect/4 only returns {:ok, _} after the certificate exchange
      # completes — an aborted handshake means the client never received a
      # certificate.
      assert {:error, reason} =
               open_tls_client(ctx.tls_port, sni: unique_hostname("unknown-sni"))

      refute reason == :econnrefused
    end

    test "absent SNI aborts the handshake (no default certificate in v1)", ctx do
      assert {:ok, baseline} = open_tls_client(ctx.tls_port, sni: ctx.host)
      close_client(baseline)

      assert {:error, reason} = open_tls_client(ctx.tls_port, sni: :none)
      refute reason == :econnrefused
    end
  end

  # D-15: the first handshakes after a site is created all miss the
  # certificate cache at once. Each miss used to rewrite the site's PEM
  # files in place, so a concurrent handshake could read an empty or
  # half-written file and fail with an internal_error alert.
  describe "concurrent first handshakes (D-15)" do
    test "every handshake on a cold certificate cache serves the whole certificate", ctx do
      SiteCache.invalidate_cert(ctx.certificate.id)

      results =
        1..30
        |> Task.async_stream(
          fn _ ->
            with {:ok, client} <-
                   open_tls_client(ctx.tls_port, sni: ctx.host, alpn: ["h2"], timeout: 10_000) do
              fingerprint = peer_cert_sha256(client)
              close_client(client)
              {:ok, fingerprint}
            end
          end,
          max_concurrency: 30,
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.all?(results, &(&1 == {:ok, ctx.cert_fixture.fingerprint_sha256})),
             "handshake failures: #{inspect(Enum.reject(results, &match?({:ok, _}, &1)))}"
    end

    test "concurrent cert_options misses all return the complete certificate and key", ctx do
      SiteCache.invalidate_cert(ctx.certificate.id)

      results =
        1..50
        |> Task.async_stream(
          fn _ -> SiteCache.cert_options(ctx.certificate.id, ctx.tenant.id) end,
          max_concurrency: 50
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert [{:ok, options}] = Enum.uniq(results)
      assert [leaf_der] = Keyword.fetch!(options, :cert)
      assert leaf_der == ctx.cert_fixture.cert_der
      assert {key_type, key_der} = Keyword.fetch!(options, :key)

      assert [{^key_type, ^key_der, :not_encrypted}] =
               :public_key.pem_decode(ctx.cert_fixture.key_pem)
    end
  end

  describe "ALPN negotiation" do
    test "negotiates h2 when the client prefers it", ctx do
      assert {:ok, client} =
               open_tls_client(ctx.tls_port, sni: ctx.host, alpn: ["h2", "http/1.1"])

      assert negotiated_alpn(client) == {:ok, "h2"}
      close_client(client)
    end

    test "negotiates http/1.1 when the client only offers http/1.1", ctx do
      assert {:ok, client} =
               open_tls_client(ctx.tls_port, sni: ctx.host, alpn: ["http/1.1"])

      assert negotiated_alpn(client) == {:ok, "http/1.1"}
      close_client(client)
    end
  end

  describe "SNI/Host cross-site mismatch (FR-003)" do
    test "SNI=site-A with Host=site-B (different tenants) gets 421 and NO upstream is contacted",
         ctx do
      upstream_b = start_upstream!()
      tenant_b = create_reverse_tenant!()
      host_b = unique_hostname("tls-b")
      {certificate_b, _fixture_b} = create_server_certificate!(tenant_b, hostname: host_b)

      create_reverse_site!(tenant_b,
        hostname: host_b,
        upstream_port: upstream_b.port,
        server_certificate_id: certificate_b.id
      )

      assert {:ok, response} =
               tls_h1_request(ctx.tls_port, sni: ctx.host, host: host_b)

      assert response.status == 421

      # Refused before any upstream contact — the Host-named site's upstream
      # (the spy) must see zero connections, and so must the SNI site's.
      assert upstream_connection_count(upstream_b) == 0
      assert upstream_connection_count(ctx.upstream) == 0
    end
  end

  describe "TLS forwarding" do
    test "matching SNI+Host request is forwarded with X-Forwarded-Proto: https", ctx do
      assert {:ok, response} =
               tls_h1_request(ctx.tls_port, sni: ctx.host, host: ctx.host, path: "/tls-hello")

      assert response.status == 200
      assert response.body =~ "upstream-ok"

      assert [raw] = upstream_requests(ctx.upstream)
      {request_line, headers} = parse_h1_head(raw)

      assert request_line == "GET /tls-hello HTTP/1.1"
      assert header_value(headers, "x-forwarded-proto") == "https"
      assert header_value(headers, "x-forwarded-host") == ctx.host
    end

    # The pipeline sees the client-facing scheme, https on this listener; a
    # step that leaves the target alone must not make that the dial scheme.
    # It did: the site's plain upstream was dialed with TLS and the client
    # got a 502.
    test "a header-only pipeline still dials a plain upstream in plain HTTP", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "header only",
        host_pattern: ctx.host,
        enabled: true,
        priority: 10,
        request_transformations: [
          %{"type" => "headers", "add" => %{"X-Pipeline" => "ran"}}
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)

      assert {:ok, response} =
               tls_h1_request(ctx.tls_port, sni: ctx.host, host: ctx.host, path: "/piped")

      assert response.status == 200
      assert response.body =~ "upstream-ok"

      assert [raw] = upstream_requests(ctx.upstream)
      {request_line, headers} = parse_h1_head(raw)
      assert request_line == "GET /piped HTTP/1.1"
      assert header_value(headers, "x-pipeline") == "ran"
    end
  end

  describe "TLS 1.2 handshake signatures (F34)" do
    @insufficient_security 71

    setup ctx do
      # An RSA leaf, like the conformance fixture testssl scans: the SHA-1
      # fallback is what OTP reaches for when no better RSA scheme is on
      # offer. (With an EC leaf the same offer still carries usable ECDSA
      # schemes, so it proves nothing.)
      host = unique_hostname("tls-rsa")
      cert_fixture = generate_self_signed_cert(host, key_type: :rsa)
      {certificate, ^cert_fixture} = create_server_certificate!(ctx.tenant, cert: cert_fixture)

      create_reverse_site!(ctx.tenant,
        hostname: host,
        upstream_port: ctx.upstream.port,
        server_certificate_id: certificate.id
      )

      %{rsa_host: host}
    end

    test "SHA-1 is never the handshake signature", ctx do
      # Baseline first: the same hand-rolled hello with a modern offer is
      # signed, so the refusal below cannot be a dead listener or a
      # malformed ClientHello.
      assert {:signed_with, scheme} =
               RawTlsHello.signature_scheme(
                 ctx.tls_port,
                 ctx.rsa_host,
                 RawTlsHello.modern_offer()
               )

      refute scheme in [:rsa_pkcs1_sha1, :ecdsa_sha1, :rsa_pkcs1_md5]

      # The offer testssl.sh is left with at the end of its signature
      # algorithm walk used to be answered with RSA+SHA1.
      assert {:alert, 2, @insufficient_security} =
               RawTlsHello.signature_scheme(
                 ctx.tls_port,
                 ctx.rsa_host,
                 RawTlsHello.legacy_only_offer()
               )
    end
  end
end
