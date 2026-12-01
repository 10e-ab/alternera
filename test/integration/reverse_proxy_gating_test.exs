defmodule AlterneraProxy.Integration.ReverseProxyGatingTest do
  @moduledoc """
  T013 — Gating layers & quota, per
  `specs/026-reverse-proxy-support/contracts/ingress_behavior.md` and
  data-model.md §7 (effective-serving state machine) / quickstart §7.

  Each gating layer, turned off independently, must make the hostname behave
  like a non-existent one (generic 421 on the plain port), while the stored
  configuration survives and serving resumes on restore WITHOUT a restart
  (FR-012/018/029/030, scenarios 5/12/13).

  Site- and tenant-level toggles are Ash writes: the SiteCache contract says
  hooks give local-node coherence before the write returns, so no manual
  cache refresh is used for them. The license flip is config-only (no Ash
  write), so it is followed by an explicit `refresh_site_cache/0`.

  TDD: setup fails on the missing Ash actions until the data layer and
  runtime land — the expected failing state.
  """

  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.ReverseProxyTestHelpers
  import AlterneraProxy.TestHelpers, only: [assert_eventually: 1]

  @moduletag :integration
  @moduletag :reverse_proxy

  setup do
    upstream = start_upstream!()
    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    host = unique_hostname("gated")

    site =
      create_reverse_site!(tenant,
        hostname: host,
        upstream_port: upstream.port
      )

    %{
      upstream: upstream,
      http_port: listeners.http_port,
      tenant: tenant,
      host: host,
      site: site
    }
  end

  defp request_status(http_port, host) do
    assert {:ok, response} = h1_request(http_port, "GET", "/", [{"Host", host}])
    response.status
  end

  describe "all gates enabled" do
    test "the request is served end-to-end", ctx do
      assert request_status(ctx.http_port, ctx.host) == 200
    end
  end

  describe "site-level gate" do
    test "site.enabled=false behaves like a non-existent hostname; re-enable resumes without restart",
         ctx do
      assert request_status(ctx.http_port, ctx.host) == 200

      disabled_site = set_reverse_site_enabled!(ctx.site, false)
      assert request_status(ctx.http_port, ctx.host) == 421

      # Config remains stored while the gate is off.
      reloaded = reload_reverse_site!(disabled_site)
      assert reloaded.enabled == false
      assert reloaded.upstream_port == ctx.upstream.port

      set_reverse_site_enabled!(reloaded, true)
      assert request_status(ctx.http_port, ctx.host) == 200
    end
  end

  describe "tenant-level gate" do
    test "tenant reverse_proxy_enabled=false behaves like a non-existent hostname; restore resumes without restart",
         ctx do
      assert request_status(ctx.http_port, ctx.host) == 200

      tenant = set_tenant_reverse_proxy!(ctx.tenant, false)
      assert request_status(ctx.http_port, ctx.host) == 421

      # Site config remains stored while the tenant gate is off.
      reloaded = reload_reverse_site!(ctx.site)
      assert reloaded.enabled == true
      assert reloaded.upstream_port == ctx.upstream.port

      set_tenant_reverse_proxy!(tenant, true)
      assert request_status(ctx.http_port, ctx.host) == 200
    end

    test "tenant disabled=true behaves like a non-existent hostname; re-enable resumes without restart",
         ctx do
      assert request_status(ctx.http_port, ctx.host) == 200

      # The plain tenant :update carries RefreshAuthCachesOnDisabledChange,
      # which refreshes the SiteCache — same local-node coherence contract
      # as the reverse_proxy_enabled toggle above.
      tenant = Ash.update!(ctx.tenant, %{disabled: true}, action: :update, authorize?: false)
      assert request_status(ctx.http_port, ctx.host) == 421

      # Site config remains stored while the tenant is disabled.
      reloaded = reload_reverse_site!(ctx.site)
      assert reloaded.enabled == true
      assert reloaded.upstream_port == ctx.upstream.port

      Ash.update!(tenant, %{disabled: false}, action: :update, authorize?: false)
      assert request_status(ctx.http_port, ctx.host) == 200
    end
  end

  describe "license gate" do
    test "license lapse via :features override behaves like a non-existent hostname; restore resumes without restart",
         ctx do
      assert request_status(ctx.http_port, ctx.host) == 200

      put_reverse_proxy_feature(false)
      refresh_site_cache()
      assert request_status(ctx.http_port, ctx.host) == 421

      # Config remains stored across the lapse.
      reloaded = reload_reverse_site!(ctx.site)
      assert reloaded.enabled == true
      assert reloaded.upstream_port == ctx.upstream.port

      put_reverse_proxy_feature(true)
      refresh_site_cache()
      assert request_status(ctx.http_port, ctx.host) == 200
    end
  end

  describe "tenant connection quota (FR-020)" do
    test "with max_concurrent_connections=1 a second concurrent connection gets 503", ctx do
      slow_upstream = start_upstream!(delay_ms: 1_500, body: "slow-ok")
      quota_tenant = create_reverse_tenant!(%{max_concurrent_connections: 1})
      quota_host = unique_hostname("quota")

      create_reverse_site!(quota_tenant,
        hostname: quota_host,
        upstream_port: slow_upstream.port
      )

      # First connection: send the request but do NOT read the response yet —
      # the slow upstream keeps it occupying the tenant's only slot.
      assert {:ok, first} = open_http_client(ctx.http_port)
      :ok = send_raw(first, build_h1_request("GET", "/slow", [{"Host", quota_host}]))

      # Give the first connection time to be admitted and claim the slot.
      Process.sleep(300)

      # Second concurrent connection: over quota -> 503.
      assert {:ok, second_response} =
               h1_request(ctx.http_port, "GET", "/", [{"Host", quota_host}])

      assert second_response.status == 503

      # The first connection still completes normally.
      assert {:ok, first_response} = recv_http_response(first)
      assert first_response.status == 200
      assert first_response.body =~ "slow-ok"
      close_client(first)
    end
  end

  # REV-5 of docs/PROXY_SECURITY_REVIEW.md. Both doors draw on the tenant's
  # quota, so a site that anonymous clients can fill would refuse the
  # tenant's forward-proxy users; a site's own cap bounds it below that.
  describe "site connection cap" do
    test "with max_concurrent_connections=1 a second concurrent connection gets 503, and only on that site",
         ctx do
      slow_upstream = start_upstream!(delay_ms: 1_500, body: "slow-ok")
      capped_host = unique_hostname("capped")
      other_host = unique_hostname("uncapped")

      capped =
        create_reverse_site!(ctx.tenant, hostname: capped_host, upstream_port: slow_upstream.port)

      update_reverse_site!(capped, %{max_concurrent_connections: 1})

      create_reverse_site!(ctx.tenant, hostname: other_host, upstream_port: ctx.upstream.port)

      # First connection: the slow upstream keeps it in the site's only slot.
      assert {:ok, first} = open_http_client(ctx.http_port)
      :ok = send_raw(first, build_h1_request("GET", "/slow", [{"Host", capped_host}]))
      Process.sleep(300)

      assert {:ok, second_response} =
               h1_request(ctx.http_port, "GET", "/", [{"Host", capped_host}])

      assert second_response.status == 503

      # The tenant's other site is not at any cap, and the refused connection
      # gave the tenant's slot back.
      assert request_status(ctx.http_port, other_host) == 200

      assert {:ok, first_response} = recv_http_response(first)
      assert first_response.status == 200
      close_client(first)

      # The slot comes back with the connection.
      assert_eventually(fn -> assert request_status(ctx.http_port, capped_host) == 200 end)
    end
  end

  describe "config changes without restart (FR-012)" do
    test "site upstream changes apply to new connections without restart", ctx do
      upstream_b = start_upstream!(body: "upstream-b")

      assert {:ok, response_a} =
               h1_request(ctx.http_port, "GET", "/", [{"Host", ctx.host}])

      assert response_a.status == 200
      assert response_a.body =~ "upstream-ok"

      update_reverse_site!(ctx.site, %{upstream_port: upstream_b.port})

      assert {:ok, response_b} =
               h1_request(ctx.http_port, "GET", "/", [{"Host", ctx.host}])

      assert response_b.status == 200
      assert response_b.body =~ "upstream-b"
    end
  end
end
