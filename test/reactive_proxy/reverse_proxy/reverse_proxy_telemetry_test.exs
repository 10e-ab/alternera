defmodule ReactiveProxy.ReverseProxy.ReverseProxyTelemetryTest do
  @moduledoc """
  Feature 033 (T004) — emission tests for the reverse-proxy front-door
  telemetry added by contract C2 (`specs/033-metrics-rework/contracts/
  telemetry_events.md`).

  Both reverse listeners (`Listener`) and the ingress (`Ingress`) were
  entirely uninstrumented, so an installation serving inbound traffic
  showed nothing under "are the front doors healthy?".

  Asserted here:

    * `reverse_proxy.accept`            — one per accepted connection
    * `reverse_proxy.handshake`         — duration + sni/site_id/tenant_id/alpn
    * `reverse_proxy.handshake_refused` — reason (`:no_sni_match` etc.)
    * `reverse_proxy.refused`           — status + reason, tenant/site when resolved

  Refusals that happen BEFORE a site is resolved carry no tenant (they
  land in the installation-global snapshot); refusals after resolution
  carry both tenant_id and site_id.
  """
  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.ReverseProxyTestHelpers
  import ReactiveProxy.TelemetryHelpers

  @moduletag :integration
  @moduletag :reverse_proxy

  @accept [:reactive_proxy, :reverse_proxy, :accept]
  @handshake [:reactive_proxy, :reverse_proxy, :handshake]
  @handshake_refused [:reactive_proxy, :reverse_proxy, :handshake_refused]
  @refused [:reactive_proxy, :reverse_proxy, :refused]

  @all_events [@accept, @handshake, @handshake_refused, @refused]

  setup do
    upstream = start_upstream!()
    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    host = unique_hostname("metrics")
    cert_fixture = generate_self_signed_cert(host)
    {certificate, _} = create_server_certificate!(tenant, cert: cert_fixture)

    site =
      create_reverse_site!(tenant,
        hostname: host,
        upstream_port: upstream.port,
        server_certificate_id: certificate.id
      )

    ref = attach(@all_events)

    %{
      upstream: upstream,
      http_port: listeners.http_port,
      tls_port: listeners.tls_port,
      tenant: tenant,
      host: host,
      site: site
    }
    |> Map.put(:ref, ref)
  end

  describe "accept" do
    test "a plain-HTTP connection emits one accept event", ctx do
      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/", [{"Host", ctx.host}])

      assert {%{count: 1}, _meta} = assert_event(ctx.ref, @accept, timeout: 2_000)
    end
  end

  describe "handshake" do
    test "a known SNI emits handshake with duration, sni, site and tenant", ctx do
      assert {:ok, client} = open_tls_client(ctx.tls_port, sni: ctx.host)
      close_client(client)

      assert {%{duration: duration}, meta} = assert_event(ctx.ref, @handshake, timeout: 2_000)
      assert is_integer(duration) and duration >= 0
      assert meta.sni == ctx.host
      assert meta.site_id == ctx.site.id
      assert meta.tenant_id == ctx.tenant.id
      assert meta.alpn == "http/1.1"
    end

    test "an unknown SNI emits handshake_refused with :no_sni_match", ctx do
      # Baseline: the port is live for the known SNI, so the refusal below
      # cannot be a dead listener.
      assert {:ok, baseline} = open_tls_client(ctx.tls_port, sni: ctx.host)
      close_client(baseline)
      assert_event(ctx.ref, @handshake, timeout: 2_000)

      assert {:error, _} = open_tls_client(ctx.tls_port, sni: unique_hostname("nobody"))

      assert {%{count: 1}, meta} = assert_event(ctx.ref, @handshake_refused, timeout: 2_000)
      assert meta.reason == :no_sni_match
    end
  end

  describe "refused" do
    test "an unknown Host emits refused 421 with no tenant attribution", ctx do
      assert {:ok, %{status: 421}} =
               h1_request(ctx.http_port, "GET", "/", [{"Host", unique_hostname("unknown")}])

      assert {%{count: 1}, meta} = assert_event(ctx.ref, @refused, timeout: 2_000)
      assert meta.status == 421
      assert meta.reason == :unknown_host

      refute Map.get(meta, :tenant_id),
             "a pre-resolution refusal must not claim a tenant: #{inspect(meta)}"
    end

    test "a plaintext foreign-authority 421 is attributed to the Host-matched site", ctx do
      # The Host matched a site before this refusal fired, so the owning
      # tenant should see it in front_door_refusals. On the plaintext listener
      # there is no SNI-pinned entry, and this used to be counted in the
      # installation-global unattributed bucket instead.
      request =
        "GET http://#{unique_hostname("elsewhere")}/x HTTP/1.1\r\n" <>
          "Host: #{ctx.host}\r\n" <>
          "Connection: close\r\n\r\n"

      assert {:ok, %{status: 421}} = raw_h1_request(ctx.http_port, request)

      assert {%{count: 1}, meta} = assert_event(ctx.ref, @refused, timeout: 2_000)
      assert meta.status == 421
      assert meta.reason == :foreign_authority
      assert meta.tenant_id == ctx.tenant.id
      assert meta.site_id == ctx.site.id
    end

    test "CONNECT emits refused 405 attributed to the pinned site's tenant", ctx do
      # CONNECT arrives on the TLS listener where SNI already pinned the
      # site, so the refusal IS tenant-attributable.
      assert {:ok, %{status: 405}} =
               tls_h1_request(ctx.tls_port,
                 sni: ctx.host,
                 method: "CONNECT",
                 path: "#{ctx.host}:443"
               )

      assert {%{count: 1}, meta} = assert_event(ctx.ref, @refused, timeout: 2_000)
      assert meta.status == 405
      assert meta.reason == :connect_refused
      assert meta.tenant_id == ctx.tenant.id
      assert meta.site_id == ctx.site.id
    end
  end
end
