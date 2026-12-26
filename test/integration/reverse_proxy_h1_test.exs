defmodule Alternera.Integration.ReverseProxyH1Test do
  @moduledoc """
  T008 — Plain-HTTP reverse ingress, per
  `specs/026-reverse-proxy-support/contracts/ingress_behavior.md`.

  TDD: written BEFORE the reverse listener / ReverseSite / ServerCertificate
  exist. Until they do, setup fails on the missing Ash actions and every test
  in this file errors — that is the expected failing state. The assertions
  are written against the ingress contract so they pass unchanged once
  T014–T023 land.

  Uses raw sockets + a byte-recording spy upstream so origin-form request
  lines and header casing can be asserted byte-for-byte.
  """

  use Alternera.DataCase, async: false

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.ReverseProxyTestHelpers

  import Alternera.SecureIngressTestHelpers,
    only: [set_tenant!: 2, without_ssrf_allowlist: 1]

  import Alternera.TestHelpers, only: [assert_eventually: 1]

  alias Alternera.Pipelines
  alias Alternera.Proxy.ConnectionTracker
  alias Alternera.Proxy.SiteCache
  alias Alternera.Settings.Defaults

  @moduletag :integration
  @moduletag :reverse_proxy

  setup do
    upstream = start_upstream!()
    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    host = unique_hostname("site-a")

    site =
      create_reverse_site!(tenant,
        hostname: host,
        upstream_port: upstream.port
      )

    %{
      upstream: upstream,
      http_port: listeners.http_port,
      tls_port: listeners.tls_port,
      tenant: tenant,
      host: host,
      site: site
    }
  end

  describe "the site's upstream pool" do
    test "a request goes through a pool of the site's own, at the default size", ctx do
      assert {:ok, %{status: 200}} = h1_request(ctx.http_port, "GET", "/", [{"Host", ctx.host}])

      assert reverse_site_pool_classes(ctx.tenant.id) == [
               {:site, ctx.site.id, Defaults.reverse_site_upstream_pool_size()}
             ]
    end

    test "a saved HTTP/2 connection limit reaches the site's row, and a cleared one goes", ctx do
      assert SiteCache.upstream_http2_connections(ctx.site.id) == nil

      site = update_reverse_site!(ctx.site, %{upstream_http2_connections: 3})
      refresh_site_cache()
      assert SiteCache.upstream_http2_connections(ctx.site.id) == 3

      update_reverse_site!(site, %{upstream_http2_connections: nil})
      refresh_site_cache()
      assert SiteCache.upstream_http2_connections(ctx.site.id) == nil
    end

    # The shared spy answers `Connection: close`, which would end the client's
    # connection with the first response: this site fronts one that keeps it.
    test "a saved size reaches the next request of a connection opened before it", ctx do
      upstream = start_upstream!(keep_alive: true)
      host = unique_hostname("site-pool")
      site = create_reverse_site!(ctx.tenant, hostname: host, upstream_port: upstream.port)
      update_reverse_site!(site, %{upstream_pool_size: 3})
      refresh_site_cache()

      {:ok, client} = open_http_client(ctx.http_port)
      keep_alive = [{"Host", host}, {"Connection", "keep-alive"}]

      :ok = send_raw(client, build_h1_request("GET", "/one", keep_alive))
      assert {:ok, %{status: 200}} = recv_http_response(client)
      assert {:site, site.id, 3} in reverse_site_pool_classes(ctx.tenant.id)

      update_reverse_site!(site, %{upstream_pool_size: 7})
      refresh_site_cache()

      :ok = send_raw(client, build_h1_request("GET", "/two", keep_alive))
      assert {:ok, %{status: 200}} = recv_http_response(client)
      assert {:site, site.id, 7} in reverse_site_pool_classes(ctx.tenant.id)

      close_client(client)
    end
  end

  describe "Host-header routing" do
    test "routes a request to the site's upstream and relays the response", ctx do
      assert {:ok, response} =
               h1_request(ctx.http_port, "GET", "/hello", [{"Host", ctx.host}])

      assert response.status == 200
      assert response.body =~ "upstream-ok"
      assert upstream_request_count(ctx.upstream) == 1
    end

    test "unknown Host gets a generic 421 and the upstream is never contacted", ctx do
      assert {:ok, response} =
               h1_request(ctx.http_port, "GET", "/", [
                 {"Host", unique_hostname("unknown")}
               ])

      assert response.status == 421
      assert upstream_connection_count(ctx.upstream) == 0
    end

    # F9. Every one of these used to reach `SiteCache.match/1` as "a host that
    # matches no site" and get the `:no_match` answer — 421, which tells the
    # client to retry on a fresh connection. None of them can ever succeed on
    # retry: the request itself is malformed (RFC 9112 §3.2 requires 400).
    # 421 is reserved for a WELL-FORMED authority naming a site we do not
    # serve, which the test above still pins.
    test "an absent or malformed Host is 400, not 421", ctx do
      malformed = [
        {"no Host header at all", "GET / HTTP/1.1\r\n\r\n"},
        {"empty Host value", "GET / HTTP/1.1\r\nHost: \r\n\r\n"},
        {"userinfo in Host", "GET / HTTP/1.1\r\nHost: user@#{ctx.host}\r\n\r\n"},
        # strip_port/1 splits at the first ":", so this arrives as a clean,
        # MATCHING host with the path already gone — it used to be forwarded
        # and answered 200.
        {"path in Host", "GET / HTTP/1.1\r\nHost: #{ctx.host}:80/path\r\n\r\n"},
        # A multi-Host request that survived a hop folding the duplicates into
        # one value. Different hops disagree about which half wins.
        {"comma-list Host", "GET / HTTP/1.1\r\nHost: #{ctx.host}, evil.example\r\n\r\n"},
        # The head never parses into a usable Host — the bare CR swallows the
        # Host line.
        {"bare-CR line ending", "GET / HTTP/1.1\rHost: #{ctx.host}\r\n\r\n"}
      ]

      for {label, raw} <- malformed do
        assert {:ok, response} = raw_h1_request(ctx.http_port, raw),
               "#{label}: expected a response"

        assert response.status == 400,
               "#{label}: expected 400, got #{response.status}"
      end

      # The HTTP/2 connection preface is the one member of this family that is
      # NOT a malformed head: `PRI * HTTP/2.0` is a well-formed request line
      # naming a version this listener does not speak, which is what 505 means
      # (RFC 9113 §3.2). It moved here from the 400 list when the F5 version
      # guard landed, and the normative suite accepts either.
      assert {:ok, %{status: 505}} =
               raw_h1_request(ctx.http_port, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")

      assert upstream_connection_count(ctx.upstream) == 0
    end

    # F3/F4. Every one of these was FORWARDED with a 200 before — we accepted
    # the bytes and handed them to the upstream unchanged, which makes us a
    # transparent pipe for a header-injection primitive. Refused at the
    # reverse door only; the forward proxy is deliberately untouched.
    test "malformed field syntax is 400, and never reaches the upstream", ctx do
      malformed = [
        # RFC 9112 §2.2 — a bare CR in a value is a response-splitting
        # primitive against any hop that treats it as a line break.
        {"bare CR in value", "GET / HTTP/1.1\r\nHost: #{ctx.host}\r\nX-Test: val\rue\r\n\r\n"},
        # NUL additionally cannot be RECORDED — Postgres text rejects it, so
        # these exchanges were quarantined as poison rows and lost.
        {"NUL in value", "GET / HTTP/1.1\r\nHost: #{ctx.host}\r\nX-Test: val\0ue\r\n\r\n"},
        {"control chars in value",
         "GET / HTTP/1.1\r\nHost: #{ctx.host}\r\nX-Test: abc\a\b\r\n\r\n"},
        # RFC 9112 §5.2: a proxy MUST reject an obs-fold or replace it with
        # SP. Forwarding it unchanged is the one option not on the list — and
        # our own parsed view already disagreed with the bytes we forwarded.
        {"obs-fold",
         "GET / HTTP/1.1\r\nHost: #{ctx.host}\r\nX-Test: value\r\n continued\r\n\r\n"},
        # RFC 9112 §5: a field name is a token, and a token is never empty.
        {"empty field name", "GET / HTTP/1.1\r\nHost: #{ctx.host}\r\n: empty-name\r\n\r\n"},
        # RFC 9112 §3.1: the request-target is US-ASCII. Raw UTF-8 bytes here
        # mean we and the next hop route on different targets.
        {"non-ASCII request target", "GET /caf\xC3\xA9 HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n"},
        {"overlong UTF-8 target", "GET /\xC0\xAF HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n"}
      ]

      for {label, raw} <- malformed do
        assert {:ok, response} = raw_h1_request(ctx.http_port, raw),
               "#{label}: expected a response"

        assert response.status == 400, "#{label}: expected 400, got #{response.status}"
      end

      assert upstream_connection_count(ctx.upstream) == 0
    end

    test "field values keep the bytes RFC 9110 §5.5 actually allows", ctx do
      # The guard must not overreach. HTAB is legal inside a field value, and
      # so is obs-text (0x80-0xFF) — refusing those would break real clients
      # for no security gain.
      legal = [
        {"HTAB in value", "GET / HTTP/1.1\r\nHost: #{ctx.host}\r\nX-Test: a\tb\r\n\r\n"},
        {"obs-text in value",
         "GET / HTTP/1.1\r\nHost: #{ctx.host}\r\nX-Test: caf\xC3\xA9\r\n\r\n"},
        {"tchar-heavy name",
         "GET / HTTP/1.1\r\nHost: #{ctx.host}\r\nX-A!#$%&'*+-.^_`|~9: v\r\n\r\n"},
        {"percent-encoded target", "GET /a%C0%AFb?q=1 HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n"}
      ]

      for {label, raw} <- legal do
        assert {:ok, response} = raw_h1_request(ctx.http_port, raw),
               "#{label}: expected a response"

        assert response.status == 200, "#{label}: expected 200, got #{response.status}"
      end
    end

    # F5. All three were FORWARDED with a 200 before, which made us the only
    # proxy in the differential run emitting a version nobody implements.
    test "a malformed HTTP-version is 400 and an unsupported major is 505", ctx do
      # RFC 9112 §2.3: `HTTP-version = "HTTP/" DIGIT "." DIGIT`. One digit
      # either side — `:erlang.decode_packet` hands `HTTP/01.01` and
      # `HTTP/1.1` back as the same `{1, 1}` tuple, so the check has to read
      # the RAW request line or it cannot see the difference at all.
      for {label, version} <- [
            {"leading zeros", "HTTP/01.01"},
            {"two-digit minor", "HTTP/1.32"},
            {"two-digit major", "HTTP/11.1"}
          ] do
        assert {:ok, response} =
                 raw_h1_request(ctx.http_port, "GET / #{version}\r\nHost: #{ctx.host}\r\n\r\n")

        assert response.status == 400, "#{label}: expected 400, got #{response.status}"
      end

      # A well-formed version we cannot speak is 505 — "your syntax is broken"
      # would be a lie, and the client can act on the difference.
      assert {:ok, response} =
               raw_h1_request(ctx.http_port, "GET / HTTP/9.9\r\nHost: #{ctx.host}\r\n\r\n")

      assert response.status == 505

      assert upstream_connection_count(ctx.upstream) == 0
    end

    test "a method that is not a token is 400", ctx do
      # RFC 9110 §9.1: `method = token`. `:erlang.decode_packet` splits the
      # line on any whitespace and the forwarder on SP only, so a tab in the
      # method made the two read different targets from the same line.
      assert {:ok, response} =
               raw_h1_request(
                 ctx.http_port,
                 "GET\t/a\tHTTP/1.1 / HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n"
               )

      assert response.status == 400
      assert upstream_connection_count(ctx.upstream) == 0
    end

    test "HTTP/1.x minor versions we do not implement are still served", ctx do
      # RFC 9112 §2.3: a recipient MAY process a higher 1.x minor as 1.1. The
      # version guard must not overreach into refusing them.
      for version <- ["HTTP/1.0", "HTTP/1.1", "HTTP/1.2", "HTTP/1.9"] do
        assert {:ok, response} =
                 raw_h1_request(ctx.http_port, "GET / #{version}\r\nHost: #{ctx.host}\r\n\r\n")

        assert response.status == 200, "#{version}: expected 200, got #{response.status}"
      end
    end

    test "asterisk-form is 400 for every method except OPTIONS", ctx do
      # RFC 9112 §3.2.4: `*` is a request for the server itself, and OPTIONS
      # is the only method it is defined for. `GET *` is a target we route on
      # and the next hop reads as a path.
      assert {:ok, response} =
               raw_h1_request(ctx.http_port, "GET * HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n")

      assert response.status == 400
      assert upstream_connection_count(ctx.upstream) == 0

      assert {:ok, response} =
               raw_h1_request(
                 ctx.http_port,
                 "OPTIONS * HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n"
               )

      assert response.status == 200
    end

    # F9: a path an upstream may normalise into another one would be
    # matched by the pipelines as written and served as resolved.
    test "a path an upstream may read as another one is 400", ctx do
      for target <- [
            "/x/../admin",
            "/x/%2E%2E/admin",
            "/x%2F..%2Fadmin",
            "/public/..;/admin",
            "/admin#",
            "/a\\b",
            "/a%5Cb",
            "/a%00b"
          ] do
        assert {:ok, response} =
                 raw_h1_request(
                   ctx.http_port,
                   "GET #{target} HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n"
                 )

        assert response.status == 400, "#{target}: expected 400, got #{response.status}"
      end

      assert upstream_connection_count(ctx.upstream) == 0
    end

    test "an escaped unreserved character goes upstream decoded, as pipelines see it", ctx do
      assert {:ok, response} =
               raw_h1_request(
                 ctx.http_port,
                 "GET /%7Euser/%61b%2Fc?x=%61 HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n"
               )

      assert response.status == 200
      assert [raw] = upstream_requests(ctx.upstream)
      assert raw |> parse_h1_head() |> elem(0) == "GET /~user/ab%2Fc?x=%61 HTTP/1.1"
    end

    test "an oversized request LINE is 400; oversized header fields stay 431", ctx do
      # 431 means "Request Header Fields Too Large". While we are still reading
      # the request line there are no header fields yet, so a 200 KB method is
      # a malformed request line, not an oversized field section.
      long_method = String.duplicate("A", 200_000)

      assert {:ok, response} =
               raw_h1_request(
                 ctx.http_port,
                 "#{long_method} / HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n"
               )

      assert response.status == 400

      # The header-field cap still answers 431.
      long_headers =
        Enum.map_join(1..2_000, "", fn i -> "X-Pad-#{i}: #{String.duplicate("v", 100)}\r\n" end)

      assert {:ok, response} =
               raw_h1_request(
                 ctx.http_port,
                 "GET / HTTP/1.1\r\nHost: #{ctx.host}\r\n#{long_headers}\r\n"
               )

      assert response.status == 431
    end
  end

  describe "forwarding fidelity" do
    test "forwards an origin-form request line to the upstream", ctx do
      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/widgets?a=1", [{"Host", ctx.host}])

      assert [raw] = upstream_requests(ctx.upstream)
      {request_line, _headers} = parse_h1_head(raw)

      # Origin-form toward an origin server — never absolute-form.
      assert request_line == "GET /widgets?a=1 HTTP/1.1"
    end

    test "preserves client header casing byte-for-byte toward the upstream", ctx do
      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/casing", [
                 {"Host", ctx.host},
                 {"X-CuStOm-HeAdEr", "MiXeD-CaSe-Value"}
               ])

      assert [raw] = upstream_requests(ctx.upstream)
      assert raw =~ "X-CuStOm-HeAdEr: MiXeD-CaSe-Value\r\n"
    end
  end

  describe "Host header policy" do
    test ":preserve (default) forwards the client Host verbatim", ctx do
      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/", [{"Host", ctx.host}])

      assert [raw] = upstream_requests(ctx.upstream)
      assert raw =~ "Host: #{ctx.host}\r\n"
    end

    test ":rewrite replaces the Host value under the existing key, preserving key casing",
         ctx do
      rewrite_upstream = start_upstream!()
      rewrite_host = unique_hostname("rewrite")

      create_reverse_site!(ctx.tenant,
        hostname: rewrite_host,
        upstream_port: rewrite_upstream.port,
        host_header_policy: :rewrite
      )

      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/", [{"hOsT", rewrite_host}])

      assert [raw] = upstream_requests(rewrite_upstream)
      {_line, headers} = parse_h1_head(raw)

      # The existing key (original casing) survives; only the value changes.
      assert {_, host_value} = Enum.find(headers, fn {k, _v} -> k == "hOsT" end)
      assert host_value =~ "127.0.0.1"
      refute host_value =~ rewrite_host
    end
  end

  # F14: a site whose upstream is the node's own public name or address
  # (which SelfLoopGuard cannot see) is stopped by a round count.
  describe "the round count (Alternera-Hops)" do
    test "each request goes upstream with the count it came with plus one", ctx do
      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/hop", [{"Host", ctx.host}])

      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/hop", [
                 {"Host", ctx.host},
                 {"Alternera-Hops", "3"},
                 {"alternera-hops", "x"}
               ])

      assert [first, second] = upstream_requests(ctx.upstream)
      assert first |> parse_h1_head() |> elem(1) |> values("alternera-hops") == ["1"]
      assert second |> parse_h1_head() |> elem(1) |> values("alternera-hops") == ["4"]
    end

    test "a request that has been round the proxy 8 times is 508, never sent", ctx do
      assert {:ok, %{status: 508}} =
               h1_request(ctx.http_port, "GET", "/hop", [
                 {"Host", ctx.host},
                 {"Alternera-Hops", "8"}
               ])

      assert upstream_requests(ctx.upstream) == []
    end
  end

  # F14 on the H1→H2 bridge (`reverse_trace_header_list/3`): the count goes
  # in the bridge's header list, not the raw head.
  describe "the round count on the H1-to-H2 bridge" do
    setup ctx do
      h2c_port = start_hops_h2_upstream!()
      update_reverse_site!(ctx.site, %{upstream_port: h2c_port})
      refresh_site_cache()
      set_tenant!(ctx.tenant, %{streaming_bridge_h1_to_h2: :force_on})
      :ok
    end

    test "the HTTP/2 upstream gets the count the request came with plus one", ctx do
      assert_eventually(fn ->
        assert {:ok, %{status: 200, body: "HTTP/2 6"}} =
                 h1_request(ctx.http_port, "GET", "/bridged-hop", [
                   {"Host", ctx.host},
                   {"Alternera-Hops", "5"}
                 ])
      end)

      assert_received {:hops_upstream, "HTTP/2", ["6"]}
    end

    test "a request that has been round the proxy 8 times is 508, never sent", ctx do
      # The bridge is up: a request that goes through reaches the upstream.
      assert_eventually(fn ->
        assert {:ok, %{status: 200}} =
                 h1_request(ctx.http_port, "GET", "/bridged-hop", [{"Host", ctx.host}])
      end)

      flush_hops_upstream()

      assert {:ok, %{status: 508}} =
               h1_request(ctx.http_port, "GET", "/bridged-hop-loop", [
                 {"Host", ctx.host},
                 {"Alternera-Hops", "8"}
               ])

      refute_receive {:hops_upstream, _protocol, _values}, 300
    end
  end

  # F14: the count is read before the pipelines and written after them, so
  # a step that sets or removes the header cannot lower it.
  describe "a step that writes Alternera-Hops" do
    test "setting it lowers no count: the upstream gets arrived + 1, and 8 is still 508", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "reset the round count",
        host_pattern: ctx.host,
        enabled: true,
        priority: 10,
        continue: true,
        on_receive: [
          %{
            "plugin" => "set",
            "settings" => %{
              "values" => [
                %{
                  "to" => %{"in" => "request_headers", "name" => "Alternera-Hops"},
                  "value" => "0"
                },
                %{"to" => %{"in" => "request_headers", "name" => "X-Step-Ran"}, "value" => "1"}
              ]
            }
          }
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)
      assert_step_cannot_lower_hops(ctx)
    end

    test "removing it lowers no count: the upstream gets arrived + 1, and 8 is still 508",
         ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "drop the round count",
        host_pattern: ctx.host,
        enabled: true,
        priority: 10,
        request_transformations: [
          %{
            "type" => "headers",
            "remove" => ["Alternera-Hops"],
            "add" => %{"X-Step-Ran" => "1"}
          }
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)
      assert_step_cannot_lower_hops(ctx)
    end

    defp assert_step_cannot_lower_hops(ctx) do
      assert_eventually(fn ->
        assert {:ok, %{status: 200}} =
                 h1_request(ctx.http_port, "GET", "/step-hop", [
                   {"Host", ctx.host},
                   {"Alternera-Hops", "3"}
                 ])

        {_line, headers} = ctx.upstream |> upstream_requests() |> List.last() |> parse_h1_head()
        # The step ran on this request.
        assert values(headers, "x-step-ran") == ["1"]
        assert values(headers, "alternera-hops") == ["4"]
      end)

      sent = upstream_request_count(ctx.upstream)

      assert {:ok, %{status: 508}} =
               h1_request(ctx.http_port, "GET", "/step-hop-loop", [
                 {"Host", ctx.host},
                 {"Alternera-Hops", "8"}
               ])

      assert upstream_request_count(ctx.upstream) == sent
    end
  end

  describe "forwarded headers (forward_headers: true)" do
    test "injects X-Forwarded-For, X-Forwarded-Proto and X-Forwarded-Host", ctx do
      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/fwd", [{"Host", ctx.host}])

      assert [raw] = upstream_requests(ctx.upstream)
      {_line, headers} = parse_h1_head(raw)

      assert header_value(headers, "x-forwarded-for") == "127.0.0.1"
      assert header_value(headers, "x-forwarded-proto") == "http"
      assert header_value(headers, "x-forwarded-host") == ctx.host
    end

    # REV-6 of docs/PROXY_SECURITY_REVIEW.md. The chain used to be appended
    # to, which left its leftmost entries, the ones an origin reads as the
    # client, to the client.
    test "a client's X-Forwarded-For chain is replaced by the address the proxy saw", ctx do
      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/fwd-chain", [
                 {"Host", ctx.host},
                 {"X-Forwarded-For", "203.0.113.7"},
                 {"x-forwarded-for", "203.0.113.8, 203.0.113.9"}
               ])

      assert [raw] = upstream_requests(ctx.upstream)
      {_line, headers} = parse_h1_head(raw)

      assert for({k, v} <- headers, String.downcase(k) == "x-forwarded-for", do: v) ==
               ["127.0.0.1"]
    end

    test "a client's Forwarded and X-Real-IP never reach the upstream", ctx do
      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/fwd-other", [
                 {"Host", ctx.host},
                 {"Forwarded", "for=203.0.113.7;proto=https"},
                 {"X-Real-IP", "203.0.113.7"},
                 {"forwarded", "for=203.0.113.8"},
                 {"X-Kept", "1"}
               ])

      assert [raw] = upstream_requests(ctx.upstream)
      {_line, headers} = parse_h1_head(raw)

      names = for {k, _v} <- headers, do: String.downcase(k)
      refute "forwarded" in names
      refute "x-real-ip" in names
      assert header_value(headers, "x-kept") == "1"
      assert header_value(headers, "x-forwarded-for") == "127.0.0.1"
    end

    test "a client's X-Forwarded-Proto and X-Forwarded-Host never reach the upstream, however many it sends",
         ctx do
      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/fwd-dup", [
                 {"Host", ctx.host},
                 {"X-Forwarded-Proto", "https"},
                 {"X-Forwarded-Host", "first.example"},
                 {"X-Forwarded-Proto", "https"},
                 {"x-forwarded-host", "second.example"}
               ])

      assert [raw] = upstream_requests(ctx.upstream)
      {_line, headers} = parse_h1_head(raw)

      values = fn name ->
        for {k, v} <- headers, String.downcase(k) == name, do: v
      end

      assert values.("x-forwarded-proto") == ["http"]
      assert values.("x-forwarded-host") == [ctx.host]
    end

    # A field name may hold `_` and `.`, and an upstream that hands headers
    # to its application as CGI variables reads `X_Forwarded_For` and
    # `X-Forwarded-For` as one: the twins leave with the client's own copies.
    test "the `_` and `.` twins of the forwarded headers never reach the upstream", ctx do
      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/fwd-twins", [
                 {"Host", ctx.host},
                 {"X_Forwarded_For", "10.0.0.1"},
                 {"x_forwarded-proto", "https"},
                 {"X.Forwarded.Host", "spoofed.example"},
                 {"X_Real_IP", "10.0.0.1"},
                 {"X_Kept", "1"}
               ])

      assert [raw] = upstream_requests(ctx.upstream)
      {_line, headers} = parse_h1_head(raw)
      names = for {k, _v} <- headers, do: String.downcase(k)

      refute "x_forwarded_for" in names
      refute "x_forwarded-proto" in names
      refute "x.forwarded.host" in names
      refute "x_real_ip" in names
      # Only the twins of the names the proxy states or drops.
      assert header_value(headers, "x_kept") == "1"
      assert header_value(headers, "x-forwarded-for") == "127.0.0.1"
      assert header_value(headers, "x-forwarded-proto") == "http"
    end

    # Frameworks build redirects from `X-Forwarded-Prefix` and route on
    # `X-Original-URL`. The proxy states neither, so one that arrives is
    # the client's word about the hop in front of the upstream.
    test "the client's other forwarding headers never reach the upstream", ctx do
      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/fwd-family", [
                 {"Host", ctx.host},
                 {"X-Forwarded-Prefix", "//evil.example"},
                 {"X-Forwarded-Port", "8443"},
                 {"X_Forwarded_Scheme", "https"},
                 {"X-Original-URL", "/admin"},
                 {"X-Rewrite-URL", "/admin"},
                 {"X-Kept", "1"}
               ])

      assert [raw] = upstream_requests(ctx.upstream)
      {_line, headers} = parse_h1_head(raw)
      names = for {k, _v} <- headers, do: String.downcase(k)

      for name <- ~w(x-forwarded-prefix x-forwarded-port x_forwarded_scheme x-original-url
                     x-rewrite-url) do
        refute name in names, name
      end

      assert header_value(headers, "x-kept") == "1"
      assert header_value(headers, "x-forwarded-for") == "127.0.0.1"
    end

    # They leave before the steps run, so a step states one for the
    # upstream and the client's copy does not ride along.
    test "a step sets a forwarding header the client may not", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "prefix for the upstream",
        host_pattern: ctx.host,
        enabled: true,
        priority: 10,
        continue: true,
        on_receive: [
          %{
            "plugin" => "set",
            "settings" => %{
              "values" => [
                %{
                  "to" => %{"in" => "request_headers", "name" => "X-Forwarded-Prefix"},
                  "value" => "/shop"
                }
              ]
            }
          }
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)

      assert_eventually(fn ->
        assert {:ok, %{status: 200}} =
                 h1_request(ctx.http_port, "GET", "/fwd-step", [
                   {"Host", ctx.host},
                   {"X-Forwarded-Prefix", "//evil.example"}
                 ])

        raw = List.last(upstream_requests(ctx.upstream))
        {_line, headers} = parse_h1_head(raw)
        values = fn name -> for {k, v} <- headers, String.downcase(k) == name, do: v end

        assert values.("x-forwarded-prefix") == ["/shop"]
      end)
    end
  end

  # No step and no upstream sees them, and the monitor still has to answer
  # who sent `X-Original-URL: /admin`: the exchange records them apart
  # (`http_exchanges.dropped_request_headers`), whatever became of it.
  describe "the recording of the forwarding headers a site dropped" do
    # The recorder's processes write through `TrafficRepo`.
    @describetag :use_traffic_repo

    @dropped %{"x-forwarded-prefix" => "//evil.example", "x-original-url" => "/admin"}

    defp spoofed(ctx, extra \\ []) do
      [
        {"Host", ctx.host},
        {"X-Forwarded-Prefix", "//evil.example"},
        {"X-Original-URL", "/admin"},
        {"X-Kept", "1"}
      ] ++ extra
    end

    defp refute_recorded_as_sent(headers) do
      names = for {name, _value} <- headers || %{}, do: String.downcase(name)
      refute "x-forwarded-prefix" in names
      refute "x-original-url" in names
    end

    test "a request no pipeline changed", ctx do
      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/dropped-plain", spoofed(ctx))

      row = await_recorded_exchange(ctx.tenant.id, "/dropped-plain")

      assert row.dropped_request_headers == @dropped
      refute_recorded_as_sent(row.request_headers)
      # No pipeline changed the head: the drop alone leaves no original.
      assert row.original_request == nil
    end

    test "a header sent twice is recorded as a request header sent twice is", ctx do
      assert {:ok, %{status: 200}} =
               h1_request(
                 ctx.http_port,
                 "GET",
                 "/dropped-twice",
                 spoofed(ctx, [{"x-original-url", "/internal"}])
               )

      row = await_recorded_exchange(ctx.tenant.id, "/dropped-twice")
      assert row.dropped_request_headers["x-original-url"] == "/admin, /internal"
    end

    test "a request a step changed: the head before the pipelines is without them", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "prefix for the upstream",
        host_pattern: ctx.host,
        enabled: true,
        priority: 10,
        continue: true,
        on_receive: [
          %{
            "plugin" => "set",
            "settings" => %{
              "values" => [
                %{
                  "to" => %{"in" => "request_headers", "name" => "X-Forwarded-Prefix"},
                  "value" => "/shop"
                }
              ]
            }
          }
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)

      assert_eventually(fn ->
        path = "/dropped-step-#{System.unique_integer([:positive])}"
        assert {:ok, %{status: 200}} = h1_request(ctx.http_port, "GET", path, spoofed(ctx))

        row = await_recorded_exchange(ctx.tenant.id, path)

        assert row.dropped_request_headers == @dropped
        # The step's own header is the forwarded one.
        assert header_value(Map.to_list(row.request_headers), "x-forwarded-prefix") == "/shop"
        assert %{"headers" => original} = row.original_request
        refute_recorded_as_sent(original)
      end)
    end

    test "a request a pipeline answered", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "answer",
        host_pattern: ctx.host,
        enabled: true,
        priority: 10,
        on_receive: [
          %{
            "plugin" => "respond",
            "settings" => %{"status" => 418, "body" => "short", "content_type" => "text/plain"}
          }
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)

      assert_eventually(fn ->
        path = "/dropped-answered-#{System.unique_integer([:positive])}"
        assert {:ok, %{status: 418}} = h1_request(ctx.http_port, "GET", path, spoofed(ctx))

        row = await_recorded_exchange(ctx.tenant.id, path)
        assert row.status == 418
        assert row.dropped_request_headers == @dropped
        refute_recorded_as_sent(row.request_headers)
      end)

      assert upstream_requests(ctx.upstream) == []
    end

    test "a request the door refused", ctx do
      assert {:ok, %{status: 508}} =
               h1_request(
                 ctx.http_port,
                 "GET",
                 "/dropped-refused",
                 spoofed(ctx, [{"Alternera-Hops", "8"}])
               )

      row = await_recorded_exchange(ctx.tenant.id, "/dropped-refused")
      assert row.status == 508
      assert row.dropped_request_headers == @dropped
      refute_recorded_as_sent(row.request_headers)
    end

    # A key header named as one of the family leaves with it, before
    # sign-in reads it, and is not stored with the rest.
    test "the site's API key header is never among them", ctx do
      update_reverse_site!(ctx.site, %{api_key_header: "x-forwarded-key"})
      refresh_site_cache()

      assert {:ok, %{status: 200}} =
               h1_request(
                 ctx.http_port,
                 "GET",
                 "/dropped-key",
                 spoofed(ctx, [{"X-Forwarded-Key", "secret-key"}])
               )

      row = await_recorded_exchange(ctx.tenant.id, "/dropped-key")
      assert row.dropped_request_headers == @dropped
      refute inspect(row) =~ "secret-key"
    end

    test "a site that does not state the forwarded headers drops and records none", ctx do
      update_reverse_site!(ctx.site, %{forward_headers: false})
      refresh_site_cache()

      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/dropped-off", spoofed(ctx))

      row = await_recorded_exchange(ctx.tenant.id, "/dropped-off")
      assert row.dropped_request_headers == nil
      assert header_value(Map.to_list(row.request_headers), "x-original-url") == "/admin"
    end
  end

  # A step's `X-Authenticated-Client` and a client's `X_Authenticated_Client`
  # are one variable to an upstream that maps headers CGI-style.
  describe "a header's `_` and `.` twins" do
    test "do not reach the upstream beside a header a step set", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "identity for the upstream",
        host_pattern: ctx.host,
        enabled: true,
        priority: 10,
        continue: true,
        on_receive: [
          %{
            "plugin" => "set",
            "settings" => %{
              "values" => [
                %{
                  "to" => %{"in" => "request_headers", "name" => "X-Authenticated-Client"},
                  "value" => "client-7"
                }
              ]
            }
          }
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)

      assert_eventually(fn ->
        assert {:ok, %{status: 200}} =
                 h1_request(ctx.http_port, "GET", "/twins", [
                   {"Host", ctx.host},
                   {"X_Authenticated_Client", "forged"},
                   {"x.authenticated.client", "forged"},
                   {"X_Kept", "1"}
                 ])

        raw = List.last(upstream_requests(ctx.upstream))
        {_line, headers} = parse_h1_head(raw)
        values = fn name -> for {k, v} <- headers, String.downcase(k) == name, do: v end

        assert values.("x-authenticated-client") == ["client-7"]
        assert values.("x_authenticated_client") == []
        assert values.("x.authenticated.client") == []
        assert values.("x_kept") == ["1"]
      end)
    end

    test "do not reach the upstream for a framing field", ctx do
      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/twins-framing", [
                 {"Host", ctx.host},
                 {"Content_Length", "40"},
                 {"Transfer.Encoding", "chunked"}
               ])

      assert [raw] = upstream_requests(ctx.upstream)
      {_line, headers} = parse_h1_head(raw)
      names = for {k, _v} <- headers, do: String.downcase(k)

      refute "content_length" in names
      refute "transfer.encoding" in names
    end
  end

  # The shared head checks at the reverse door, on the request that opens
  # the connection and on a later one.
  describe "request heads two hops would read differently" do
    # RFC 9112 §6.1: an HTTP/1.0 message with Transfer-Encoding has faulty
    # framing. It was relayed chunked on an HTTP/1.0 request line.
    test "an HTTP/1.0 request with Transfer-Encoding is 400 and never forwarded", ctx do
      assert {:ok, %{status: 400}} =
               raw_h1_request(
                 ctx.http_port,
                 "POST /te10 HTTP/1.0\r\nHost: #{ctx.host}\r\nTransfer-Encoding: chunked\r\n\r\n" <>
                   "5\r\nhello\r\n0\r\n\r\n"
               )

      assert upstream_request_count(ctx.upstream) == 0
    end

    # `Integer.parse/1` read `:80abc` as port 80 and the value was forwarded
    # as written.
    test "a Host whose port is not a port is 400 and never forwarded", ctx do
      for port <- ["80abc", "80:x", "99999999"] do
        assert {:ok, %{status: 400}} =
                 raw_h1_request(
                   ctx.http_port,
                   "GET /port HTTP/1.1\r\nHost: #{ctx.host}:#{port}\r\nConnection: close\r\n\r\n"
                 )
      end

      assert upstream_request_count(ctx.upstream) == 0
    end

    # The WebSocket handoff read one Upgrade line and sent them all: a second
    # offered the upstream `h2c` beside the handshake.
    test "a request with two Upgrade lines is 400 and never forwarded", ctx do
      assert {:ok, %{status: 400}} =
               raw_h1_request(
                 ctx.http_port,
                 "GET /ws HTTP/1.1\r\nHost: #{ctx.host}\r\n" <>
                   "Upgrade: websocket\r\nUpgrade: h2c\r\nConnection: Upgrade\r\n" <>
                   "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" <>
                   "Sec-WebSocket-Version: 13\r\n\r\n"
               )

      assert upstream_request_count(ctx.upstream) == 0
    end
  end

  # RFC 9110 §7.6.1: the fields a client's `Connection` names are the
  # client's lines. They were removed at the send, after the pipelines, so a
  # client naming a header a step wrote for the upstream deleted it.
  describe "fields the client's Connection names" do
    test "leave, and a header a step wrote under one of their names reaches the upstream",
         ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "identity for the upstream",
        host_pattern: ctx.host,
        enabled: true,
        priority: 10,
        continue: true,
        on_receive: [
          %{
            "plugin" => "set",
            "settings" => %{
              "values" => [
                %{
                  "to" => %{"in" => "request_headers", "name" => "X-Authenticated-Client"},
                  "value" => "client-7"
                }
              ]
            }
          }
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)

      assert_eventually(fn ->
        assert {:ok, %{status: 200}} =
                 h1_request(ctx.http_port, "GET", "/nominated", [
                   {"Host", ctx.host},
                   {"X-Authenticated-Client", "forged"},
                   {"X-Hop", "secret"},
                   {"Connection", "X-Authenticated-Client, X-Hop"}
                 ])

        raw = List.last(upstream_requests(ctx.upstream))
        {_line, headers} = parse_h1_head(raw)
        values = fn name -> for {k, v} <- headers, String.downcase(k) == name, do: v end

        assert values.("x-authenticated-client") == ["client-7"]
        assert values.("x-hop") == []
        assert values.("connection") == []
      end)
    end
  end

  # REV-6 on the leg where an HTTP/1.1 client's request goes to an HTTP/2
  # upstream through the H1→H2 bridge: the same three headers, stated by
  # the proxy, and none of the client's Forwarded or X-Real-IP.
  describe "forwarded headers on the H1-to-H2 bridge" do
    defmodule H2HeaderEcho do
      @behaviour Plug

      @impl Plug
      def init(opts), do: opts

      @impl Plug
      def call(conn, _opts) do
        protocol = conn |> Plug.Conn.get_http_protocol() |> to_string()
        lines = for {k, v} <- conn.req_headers, do: k <> ": " <> v <> "\n"
        Plug.Conn.send_resp(conn, 200, [protocol, "\n" | lines])
      end
    end

    setup ctx do
      {:ok, bandit} =
        Bandit.start_link(
          plug: H2HeaderEcho,
          scheme: :http,
          port: 0,
          ip: {127, 0, 0, 1},
          thousand_island_options: [num_acceptors: 1]
        )

      on_exit(fn ->
        try do
          Supervisor.stop(bandit, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end)

      {:ok, {_ip, h2c_port}} = ThousandIsland.listener_info(bandit)
      update_reverse_site!(ctx.site, %{upstream_port: h2c_port})
      refresh_site_cache()
      set_tenant!(ctx.tenant, %{streaming_bridge_h1_to_h2: :force_on})
      :ok
    end

    defp echoed(body) do
      [protocol | lines] = String.split(body, "\n", trim: true)

      headers =
        for line <- lines do
          [k, v] = String.split(line, ": ", parts: 2)
          {k, v}
        end

      {protocol, headers}
    end

    test "the proxy states X-Forwarded-*, and the client's own never reach the upstream", ctx do
      assert_eventually(fn ->
        assert {:ok, %{status: 200, body: body}} =
                 h1_request(ctx.http_port, "GET", "/bridged-fwd", [
                   {"Host", ctx.host},
                   {"X-Forwarded-For", "203.0.113.7"},
                   {"X-Forwarded-Proto", "https"},
                   {"X-Forwarded-Host", "spoofed.example"},
                   {"Forwarded", "for=203.0.113.7;proto=https"},
                   {"X-Real-IP", "203.0.113.7"},
                   {"X-Kept", "1"}
                 ])

        assert {"HTTP/2", headers} = echoed(body)
        values = fn name -> for {k, v} <- headers, k == name, do: v end

        assert values.("x-forwarded-for") == ["127.0.0.1"]
        assert values.("x-forwarded-proto") == ["http"]
        assert values.("x-forwarded-host") == [ctx.host]
        assert values.("forwarded") == []
        assert values.("x-real-ip") == []
        assert values.("x-kept") == ["1"]
      end)
    end

    test "the `_` and `.` twins of the forwarded headers never reach the upstream", ctx do
      assert_eventually(fn ->
        assert {:ok, %{status: 200, body: body}} =
                 h1_request(ctx.http_port, "GET", "/bridged-twins", [
                   {"Host", ctx.host},
                   {"X_Forwarded_For", "10.0.0.1"},
                   {"X.Forwarded.Proto", "https"},
                   {"X_Real_IP", "10.0.0.1"},
                   {"X_Kept", "1"}
                 ])

        assert {"HTTP/2", headers} = echoed(body)
        values = fn name -> for {k, v} <- headers, k == name, do: v end

        assert values.("x_forwarded_for") == []
        assert values.("x.forwarded.proto") == []
        assert values.("x_real_ip") == []
        assert values.("x_kept") == ["1"]
        assert values.("x-forwarded-for") == ["127.0.0.1"]
      end)
    end

    test "the client's other forwarding headers and a header's twin never reach the upstream",
         ctx do
      assert_eventually(fn ->
        assert {:ok, %{status: 200, body: body}} =
                 h1_request(ctx.http_port, "GET", "/bridged-family", [
                   {"Host", ctx.host},
                   {"X-Forwarded-Prefix", "//evil.example"},
                   {"X-Original-URL", "/admin"},
                   {"X-Tenant", "a"},
                   {"X_Tenant", "b"},
                   {"Content_Length", "40"}
                 ])

        assert {"HTTP/2", headers} = echoed(body)
        values = fn name -> for {k, v} <- headers, k == name, do: v end

        assert values.("x-forwarded-prefix") == []
        assert values.("x-original-url") == []
        assert values.("x-tenant") == ["a"]
        assert values.("x_tenant") == []
        assert values.("content_length") == []
      end)
    end

    # RFC 9110 §7.6.1 on the bridge: the fields a client's `Connection`
    # names are the client's lines. The bridge dropped every header of a
    # nominated name, the one a pipeline step had written included.
    test "a header a step wrote survives the client naming it in Connection", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "identity for the upstream",
        host_pattern: ctx.host,
        enabled: true,
        priority: 10,
        continue: true,
        on_receive: [
          %{
            "plugin" => "set",
            "settings" => %{
              "values" => [
                %{
                  "to" => %{"in" => "request_headers", "name" => "X-Authenticated-Client"},
                  "value" => "client-7"
                }
              ]
            }
          }
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)

      assert_eventually(fn ->
        assert {:ok, %{status: 200, body: body}} =
                 h1_request(ctx.http_port, "GET", "/bridged-nominated", [
                   {"Host", ctx.host},
                   {"X-Authenticated-Client", "forged"},
                   {"X-Hop", "secret"},
                   {"Connection", "X-Authenticated-Client, X-Hop"}
                 ])

        assert {"HTTP/2", headers} = echoed(body)
        values = fn name -> for {k, v} <- headers, k == name, do: v end

        assert values.("x-authenticated-client") == ["client-7"]
        assert values.("x-hop") == []
      end)
    end
  end

  describe "not an open proxy" do
    test "CONNECT is refused with 405 and never tunneled", ctx do
      request =
        "CONNECT example.com:443 HTTP/1.1\r\n" <>
          "Host: example.com:443\r\n" <>
          "Connection: close\r\n\r\n"

      assert {:ok, response} = raw_h1_request(ctx.http_port, request)
      assert response.status == 405
      assert upstream_connection_count(ctx.upstream) == 0
    end

    test "absolute-form request naming a foreign authority is refused with 421", ctx do
      foreign = unique_hostname("foreign")

      request =
        "GET http://#{foreign}/steal HTTP/1.1\r\n" <>
          "Host: #{foreign}\r\n" <>
          "Connection: close\r\n\r\n"

      assert {:ok, response} = raw_h1_request(ctx.http_port, request)
      assert response.status == 421
      assert upstream_connection_count(ctx.upstream) == 0
    end

    test "absolute-form request naming the matched site is routed under the same rules",
         ctx do
      request =
        "GET http://#{ctx.host}/abs-ok HTTP/1.1\r\n" <>
          "Host: #{ctx.host}\r\n" <>
          "Connection: close\r\n\r\n"

      assert {:ok, response} = raw_h1_request(ctx.http_port, request)
      assert response.status == 200
      assert upstream_request_count(ctx.upstream) == 1
    end

    # The foreign-authority check reads the authority of an `http(s)://`
    # target. Any other target that is not origin-form passed it with no
    # authority to compare, and went to the upstream as the client wrote it.
    test "a target that is neither origin-form nor http(s) absolute-form is 400", ctx do
      foreign = unique_hostname("foreign")

      targets = [
        {"another scheme", "ws://#{foreign}/x"},
        {"a scheme this door does not read", "HTTP://#{foreign}/x"},
        {"authority-form without CONNECT", "#{foreign}:80"},
        {"no leading slash", "x"}
      ]

      for {label, target} <- targets do
        request = "GET #{target} HTTP/1.1\r\nHost: #{ctx.host}\r\nConnection: close\r\n\r\n"

        assert {:ok, response} = raw_h1_request(ctx.http_port, request),
               "#{label}: expected a response"

        assert response.status == 400, "#{label}: expected 400, got #{response.status}"
      end

      assert upstream_connection_count(ctx.upstream) == 0
    end

    # The upgraded connection is served by the HTTP/2 codec, and the handoff
    # did not carry the reverse context — so the pinned site, its fixed
    # upstream and the per-stream authority check were all gone after the
    # 101. A server may ignore an Upgrade offer (RFC 9110 §7.8); this door
    # does, and serves the request as the HTTP/1.1 request it also is.
    test "an `Upgrade: h2c` offer is ignored and the request is served as HTTP/1.1", ctx do
      request =
        "GET /h2c-offer HTTP/1.1\r\n" <>
          "Host: #{ctx.host}\r\n" <>
          "Connection: Upgrade, HTTP2-Settings\r\n" <>
          "Upgrade: h2c\r\n" <>
          "HTTP2-Settings: AAMAAABkAAQAAP__\r\n\r\n"

      assert {:ok, response} = raw_h1_request(ctx.http_port, request)

      refute response.status == 101,
             "the reverse door must not switch to h2c: the upgraded connection is not pinned to the site"

      assert response.status == 200
      assert response.body =~ "upstream-ok"
      assert upstream_request_count(ctx.upstream) == 1
    end
  end

  # The ingress routes the request that opens a connection. Every later
  # request on it is read by the forwarder, which has to hold it to the same
  # route: the site the connection was pinned to, no `CONNECT`, a `Host`.
  describe "later requests on a keep-alive connection" do
    # The shared spy answers `Connection: close`, which ends the client's
    # connection with the first response. These cases need a second request
    # on it, so their site fronts an upstream that keeps the connection.
    setup ctx do
      upstream = start_upstream!(keep_alive: true)
      host = unique_hostname("site-ka")
      site = create_reverse_site!(ctx.tenant, hostname: host, upstream_port: upstream.port)

      %{upstream: upstream, host: host, site: site}
    end

    test "a request naming the pinned site again is served", ctx do
      assert {:ok, response} =
               second_request(ctx, "GET /second HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n")

      assert response.status == 200
      assert upstream_request_count(ctx.upstream) == 2
    end

    # F9: the forwarder reads the later requests itself, and judges their
    # paths as the ingress judged the first one's.
    test "a path an upstream may read as another one is 400 and is not forwarded", ctx do
      request = "GET /x/%2e%2e/admin HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n"

      assert {:ok, response} = second_request(ctx, request)
      assert response.status == 400
      assert upstream_request_count(ctx.upstream) == 1
    end

    test "an escaped unreserved character is decoded before it is forwarded", ctx do
      request = "GET /%7Esecond HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n"

      assert {:ok, %{status: 200}} = second_request(ctx, request)
      assert [_first, second] = upstream_requests(ctx.upstream)
      assert second |> parse_h1_head() |> elem(0) == "GET /~second HTTP/1.1"
    end

    test "a Host that names no site is 421 and is not forwarded", ctx do
      request = "GET /second HTTP/1.1\r\nHost: #{unique_hostname("unknown")}\r\n\r\n"

      assert {:ok, response} = second_request(ctx, request)
      assert response.status == 421
      assert upstream_request_count(ctx.upstream) == 1
    end

    test "a Host that names another site is 421 and reaches neither upstream", ctx do
      other_upstream = start_upstream!()
      other_host = unique_hostname("site-b")

      create_reverse_site!(ctx.tenant, hostname: other_host, upstream_port: other_upstream.port)

      request = "GET /second HTTP/1.1\r\nHost: #{other_host}\r\n\r\n"

      assert {:ok, response} = second_request(ctx, request)
      assert response.status == 421
      assert upstream_request_count(ctx.upstream) == 1
      assert upstream_connection_count(other_upstream) == 0
    end

    test "an absolute-form target naming a foreign authority is 421", ctx do
      request =
        "GET http://#{unique_hostname("foreign")}/second HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n"

      assert {:ok, response} = second_request(ctx, request)
      assert response.status == 421
      assert upstream_request_count(ctx.upstream) == 1
    end

    test "a request with no Host is 400", ctx do
      assert {:ok, response} = second_request(ctx, "GET /second HTTP/1.1\r\n\r\n")
      assert response.status == 400
      assert upstream_request_count(ctx.upstream) == 1
    end

    test "CONNECT is 405", ctx do
      request = "CONNECT #{ctx.host}:443 HTTP/1.1\r\nHost: #{ctx.host}:443\r\n\r\n"

      assert {:ok, response} = second_request(ctx, request)
      assert response.status == 405
      assert upstream_request_count(ctx.upstream) == 1
    end

    test "a target that is neither origin-form nor http(s) absolute-form is 400", ctx do
      request = "GET ws://#{unique_hostname("foreign")}/x HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n"

      assert {:ok, response} = second_request(ctx, request)
      assert response.status == 400
      assert upstream_request_count(ctx.upstream) == 1
    end

    test "a site disabled while the connection is open is 421 at the next request", ctx do
      request = "GET /second HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n"

      assert {:ok, response} =
               second_request(ctx, request, fn ->
                 set_reverse_site_enabled!(ctx.site, false)
               end)

      assert response.status == 421
      assert upstream_request_count(ctx.upstream) == 1
    end

    # One connection: a first request the ingress routes to the site, then
    # `request`. Returns the answer to the second. `between` runs after the
    # first answer.
    defp second_request(ctx, request, between \\ fn -> :ok end) do
      {:ok, client} = open_http_client(ctx.http_port)

      try do
        :ok = send_raw(client, "GET /first HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n")
        assert {:ok, %{status: 200}} = recv_http_response(client)

        between.()

        :ok = send_raw(client, request)
        recv_http_response(client)
      after
        close_client(client)
      end
    end
  end

  # Rules match the scheme the client reached the site over. An absolute-form
  # target names a scheme of its own, and the client chooses it: matched on
  # that, `GET https://site/x` over the plaintext listener skipped every rule
  # written for plaintext requests (an "if http, redirect to https" rule, for
  # one) and was recorded as https.
  describe "the scheme a reverse request is matched on" do
    setup ctx do
      rule_target = start_upstream!(body: "plaintext-rule")

      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "plaintext requests only",
        host_pattern: ctx.host,
        enabled: true,
        priority: 10,
        conditions: [%{"type" => "scheme", "value" => "http"}],
        request_transformations: [
          %{"type" => "rewrite_host", "target_host" => "127.0.0.1:#{rule_target.port}"}
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)
      %{rule_target: rule_target}
    end

    test "is the listener's, whatever the target says", ctx do
      assert {:ok, %{status: 200, body: "plaintext-rule"}} =
               raw_h1_request(
                 ctx.http_port,
                 "GET https://#{ctx.host}/x HTTP/1.1\r\nHost: #{ctx.host}\r\nConnection: close\r\n\r\n"
               )
    end
  end

  # A `rewrite_host` rule wins over the site's upstream, and its target is
  # not the site's configuration: it is dialed under the client-SSRF guard,
  # as it is on the forward door.
  describe "a rule that rewrites the target of a reverse request" do
    setup ctx do
      rule_target = start_upstream!(body: "rule-target-ok")

      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "site -> another loopback port",
        host_pattern: ctx.host,
        enabled: true,
        priority: 10,
        request_transformations: [
          %{"type" => "rewrite_host", "target_host" => "127.0.0.1:#{rule_target.port}"}
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)
      %{rule_target: rule_target}
    end

    test "is dialed under the SSRF guard", ctx do
      # With loopback allowlisted (the test configuration) the rule's target
      # is reached: the rule matches and wins over the site's upstream.
      assert {:ok, %{status: 200, body: "rule-target-ok"}} =
               h1_request(ctx.http_port, "GET", "/allowed", [{"Host", ctx.host}])

      assert upstream_request_count(ctx.rule_target) == 1

      without_ssrf_allowlist(fn ->
        assert {:ok, response} =
                 h1_request(ctx.http_port, "GET", "/guarded", [{"Host", ctx.host}])

        assert response.status == 502
        assert response.body =~ "request blocked by SSRF protection"
      end)

      assert upstream_connection_count(ctx.rule_target) == 1
      assert upstream_request_count(ctx.upstream) == 0
    end
  end

  # A step that changes the scheme alone (a `protocol` rewrite on a request
  # whose port is not the scheme's default, so the port stays) does not move
  # the target: the site's upstream is dialed, with the scheme the step set.
  # The site's upstream here is configured as https but speaks plaintext, so
  # only a dial that takes the step's scheme reaches it.
  describe "a rule that changes only the scheme of a reverse request" do
    defmodule H2cEcho do
      @behaviour Plug

      @impl Plug
      def init(opts), do: opts

      @impl Plug
      def call(conn, _opts) do
        protocol = conn |> Plug.Conn.get_http_protocol() |> to_string()
        Plug.Conn.send_resp(conn, 200, protocol <> " " <> conn.request_path)
      end
    end

    setup ctx do
      tls_host = unique_hostname("scheme-only")
      {cert, _fixture} = create_server_certificate!(ctx.tenant, hostname: tls_host)
      plain = start_upstream!(body: "plain-upstream")

      site =
        create_reverse_site!(ctx.tenant,
          hostname: tls_host,
          upstream_scheme: :https,
          upstream_port: plain.port,
          server_certificate_id: cert.id
        )

      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "scheme only -> http",
        host_pattern: tls_host,
        enabled: true,
        priority: 10,
        request_transformations: [%{"type" => "protocol", "target_protocol" => "http"}]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)
      %{tls_host: tls_host, plain: plain, scheme_site: site}
    end

    defp scheme_only_request(ctx, path) do
      tls_h1_request(ctx.tls_port,
        sni: ctx.tls_host,
        host: "#{ctx.tls_host}:#{ctx.tls_port}",
        path: path
      )
    end

    test "dials the site's upstream with the scheme the step set", ctx do
      assert {:ok, %{status: 200, body: "plain-upstream"}} = scheme_only_request(ctx, "/x")
      assert upstream_request_count(ctx.plain) == 1
    end

    test "is checked against the outbound policy as the scheme it dials", ctx do
      # Plaintext HTTP/1.1 is the only outbound protocol allowed. The site's
      # configured scheme is https, but the step made the dial plaintext:
      # the policy must judge that dial, not the configured one.
      set_tenant!(ctx.tenant, %{allowed_outbound_protocols: [:http1]})

      assert {:ok, %{status: 200, body: "plain-upstream"}} = scheme_only_request(ctx, "/policy")
      assert upstream_request_count(ctx.plain) == 1
    end

    test "takes the step's scheme on the H1-to-H2 bridge", ctx do
      {:ok, bandit} =
        Bandit.start_link(
          plug: H2cEcho,
          scheme: :http,
          port: 0,
          ip: {127, 0, 0, 1},
          thousand_island_options: [num_acceptors: 1]
        )

      on_exit(fn ->
        try do
          Supervisor.stop(bandit, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end)

      {:ok, {_ip, h2c_port}} = ThousandIsland.listener_info(bandit)

      update_reverse_site!(ctx.scheme_site, %{upstream_port: h2c_port})
      refresh_site_cache()
      set_tenant!(ctx.tenant, %{streaming_bridge_h1_to_h2: :force_on})

      assert_eventually(fn ->
        assert {:ok, %{status: 200, body: "HTTP/2 /bridged"}} =
                 scheme_only_request(ctx, "/bridged")
      end)
    end
  end

  # A site's upstream is what a tenant admin typed. A loopback or private
  # upstream is for the installation's allowlist to admit; without it the
  # dial is refused, as a client's target would be.
  describe "the site's own upstream" do
    test "on loopback is dialed only when the SSRF allowlist admits it", ctx do
      # Refused first: the guard runs at connect, and an allowed request
      # could leave a pooled connection for the next one to reuse.
      without_ssrf_allowlist(fn ->
        assert {:ok, response} =
                 h1_request(ctx.http_port, "GET", "/site-upstream", [{"Host", ctx.host}])

        assert response.status == 502
        assert response.body =~ "request blocked by SSRF protection"
      end)

      assert upstream_connection_count(ctx.upstream) == 0

      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/site-upstream", [{"Host", ctx.host}])

      assert upstream_request_count(ctx.upstream) == 1
    end
  end

  describe "ConnectionTracker classification" do
    # The Listener registers every reverse connection as `:pending` before the
    # head is read. Until the ingress promoted it, the row stayed `:pending`
    # with a nil shutdown target for the connection's whole life, so the
    # shutdown coordinator force-killed it in phase 1 instead of letting a
    # mid-response handler finish, and `/up` / the monitor counted it as a
    # protocol-less connection.
    test "a dispatched plain-HTTP connection is tracked as :http with a socket target", ctx do
      slow_upstream = start_upstream!(delay_ms: 1_500)
      slow_host = unique_hostname("slow")
      create_reverse_site!(ctx.tenant, hostname: slow_host, upstream_port: slow_upstream.port)

      ConnectionTracker.init_table()

      {:ok, client} = open_http_client(ctx.http_port)
      {:ok, client_addr} = :inet.sockname(client.socket)
      :ok = send_raw(client, build_h1_request("GET", "/slow", [{"Host", slow_host}]))

      # The response is still pending at the upstream, so the handler is
      # inside the codec — exactly where a shutdown would find it. The table
      # is VM-wide, so pick this client's row by the accepted socket's peer
      # rather than counting rows other tests may have left in it.
      row =
        assert_eventually(fn ->
          assert [row] = Enum.filter(tracked_rows(), &accepted_from?(&1, client_addr)),
                 "expected one tracked connection for #{inspect(client_addr)}, " <>
                   "got #{inspect(tracked_rows())}"

          row
        end)

      assert {_conn_id, pid, _last_activity, :http, {:sync_socket, socket, :gen_tcp}} = row
      assert Process.alive?(pid)
      assert is_port(socket)

      assert {:ok, %{status: 200}} = recv_http_response(client)
      close_client(client)
    end

    defp tracked_rows, do: :ets.tab2list(:proxy_connections)

    defp accepted_from?({_id, _pid, _last, _kind, {:sync_socket, socket, :gen_tcp}}, addr),
      do: :inet.peername(socket) == {:ok, addr}

    defp accepted_from?(_row, _addr), do: false
  end

  describe "upstream failure surfaces" do
    test "upstream connection refused surfaces as 502", ctx do
      down_host = unique_hostname("down")

      create_reverse_site!(ctx.tenant,
        hostname: down_host,
        upstream_port: refused_port()
      )

      assert {:ok, response} =
               h1_request(ctx.http_port, "GET", "/", [{"Host", down_host}])

      assert response.status == 502
    end
  end

  describe "the correlation header" do
    # The recorder's processes write through `TrafficRepo`.
    @describetag use_traffic_repo: true

    defp correlated_get(ctx, path, headers) do
      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", path, [{"Host", ctx.host} | headers])

      raw = List.last(upstream_requests(ctx.upstream))
      {_line, sent} = parse_h1_head(raw)
      {values(sent, "x-correlation-id"), await_recorded_exchange(ctx.tenant.id, path)}
    end

    test "is neither recorded nor added while the tenant names none", ctx do
      update_reverse_site!(ctx.site, %{send_correlation_id: true})

      assert {["abc"], %{correlation_id: nil}} =
               correlated_get(ctx, "/correlation-unset", [{"X-Correlation-ID", "abc"}])

      assert {[], %{correlation_id: nil}} = correlated_get(ctx, "/correlation-unset-2", [])
    end

    test "is recorded as the client sent it, and not added without the option", ctx do
      set_correlation_header!(ctx.tenant, "X-Correlation-ID")

      assert {["abc"], %{correlation_id: "abc"}} =
               correlated_get(ctx, "/correlation-client", [{"X-Correlation-ID", "abc"}])

      assert {[], %{correlation_id: nil}} = correlated_get(ctx, "/correlation-none", [])
    end

    test "is added with the exchange's id, which the row records", ctx do
      set_correlation_header!(ctx.tenant, "X-Correlation-ID")
      update_reverse_site!(ctx.site, %{send_correlation_id: true})

      assert {[sent], row} = correlated_get(ctx, "/correlation-added", [])
      assert sent == row.id
      assert row.correlation_id == row.id
      # Added on the wire: the recorded head is the client's.
      refute Map.has_key?(row.request_headers, "x-correlation-id")
    end

    test "sent twice is left alone and records nothing", ctx do
      set_correlation_header!(ctx.tenant, "X-Correlation-ID")
      update_reverse_site!(ctx.site, %{send_correlation_id: true})
      twice = [{"X-Correlation-ID", "a"}, {"x-correlation-id", "b"}]

      assert {["a", "b"], %{correlation_id: nil}} =
               correlated_get(ctx, "/correlation-twice", twice)
    end

    test "is added without the client's twins of it", ctx do
      set_correlation_header!(ctx.tenant, "X-Correlation-ID")
      update_reverse_site!(ctx.site, %{send_correlation_id: true})
      twins = [{"X_Correlation_Id", "abc"}, {"x.correlation.id", "abc"}]

      assert {[sent], row} = correlated_get(ctx, "/correlation-twins", twins)
      assert sent == row.id
      {_line, headers} = parse_h1_head(List.last(upstream_requests(ctx.upstream)))
      assert values(headers, "x_correlation_id") == []
      assert values(headers, "x.correlation.id") == []
    end

    test "is added on the way to an HTTP/2 upstream", ctx do
      update_reverse_site!(ctx.site, %{
        upstream_port: start_hops_h2_upstream!(),
        send_correlation_id: true
      })

      refresh_site_cache()
      set_tenant!(ctx.tenant, %{streaming_bridge_h1_to_h2: :force_on})
      set_correlation_header!(ctx.tenant, "X-Correlation-ID")

      assert {:ok, %{status: 200, body: "HTTP/2" <> _}} =
               h1_request(ctx.http_port, "GET", "/correlation-h2", [
                 {"Host", ctx.host},
                 {"X_Correlation_Id", "abc"}
               ])

      assert_receive {:h2_upstream_headers, headers}, 5_000
      row = await_recorded_exchange(ctx.tenant.id, "/correlation-h2")
      assert values(headers, "x-correlation-id") == [row.id]
      assert values(headers, "x_correlation_id") == []
      assert row.correlation_id == row.id
    end
  end

  describe "trace and timing headers" do
    defp values(headers, lname), do: for({k, v} <- headers, String.downcase(k) == lname, do: v)

    test "a site adds none of them by default", ctx do
      assert {:ok, %{status: 200} = response} =
               h1_request(ctx.http_port, "GET", "/trace-off", [{"Host", ctx.host}])

      assert [raw] = upstream_requests(ctx.upstream)
      {_line, headers} = parse_h1_head(raw)

      assert values(headers, "traceparent") == []
      assert values(headers, "x-request-start") == []
      assert values(response.headers, "server-timing") == []
    end

    test "send_traceparent starts a sampled trace named after the exchange", ctx do
      update_reverse_site!(ctx.site, %{send_traceparent: true})

      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/trace-on", [{"Host", ctx.host}])

      assert [raw] = upstream_requests(ctx.upstream)
      {_line, headers} = parse_h1_head(raw)

      assert [value] = values(headers, "traceparent")
      assert ["00", trace, parent, "01"] = String.split(value, "-")
      # The exchange is its own trace: its id is the trace-id, and its
      # right-most 8 bytes the parent-id.
      assert parent == binary_part(trace, 16, 16)
    end

    test "send_traceparent leaves a client's traceparent as it came, even an invalid one", ctx do
      update_reverse_site!(ctx.site, %{send_traceparent: true})
      valid = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-00"

      for {path, value} <- [{"/trace-valid", valid}, {"/trace-invalid", "not-a-traceparent"}] do
        assert {:ok, %{status: 200}} =
                 h1_request(ctx.http_port, "GET", path, [
                   {"Host", ctx.host},
                   {"TraceParent", value}
                 ])
      end

      assert [valid_raw, invalid_raw] = upstream_requests(ctx.upstream)
      assert {_line, valid_headers} = parse_h1_head(valid_raw)
      assert {_line, invalid_headers} = parse_h1_head(invalid_raw)

      assert values(valid_headers, "traceparent") == [valid]
      assert values(invalid_headers, "traceparent") == ["not-a-traceparent"]
    end

    test "send_request_start states the arrival in place of the client's", ctx do
      update_reverse_site!(ctx.site, %{send_request_start: true})
      before = System.os_time(:microsecond)

      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/request-start", [
                 {"Host", ctx.host},
                 {"X-Request-Start", "t=1"},
                 {"x-request-start", "t=2"}
               ])

      assert [raw] = upstream_requests(ctx.upstream)
      {_line, headers} = parse_h1_head(raw)

      assert ["t=" <> micros] = values(headers, "x-request-start")
      at = String.to_integer(micros)
      assert at >= before and at <= System.os_time(:microsecond)
    end

    test "send_server_timing adds the proxy's metrics after the upstream's own", ctx do
      upstream =
        start_upstream!(response_headers: [{"Server-Timing", "db;dur=53"}])

      host = unique_hostname("timing")

      create_reverse_site!(ctx.tenant,
        hostname: host,
        upstream_port: upstream.port
      )
      |> update_reverse_site!(%{send_server_timing: true})

      assert {:ok, %{status: 200} = response} =
               h1_request(ctx.http_port, "GET", "/timing", [{"Host", host}])

      assert ["db;dur=53", ours] = values(response.headers, "server-timing")
      assert ours =~ ~r/^alternera-total;dur=\d+\.\d{3}, /
      assert ours =~ ~r/alternera-upstream;dur=\d+\.\d{3}$/
    end

    test "a Configuration step turns Server-Timing on for a site that has it off", ctx do
      configure_server_timing!(ctx, true)

      assert {:ok, %{status: 200} = response} =
               h1_request(ctx.http_port, "GET", "/timing", [{"Host", ctx.host}])

      assert [ours] = values(response.headers, "server-timing")
      assert ours =~ ~r/^alternera-total;dur=\d+\.\d{3}, /
      assert ours =~ ~r/alternera-upstream;dur=\d+\.\d{3}$/
    end

    test "a Configuration step turns Server-Timing off for a site that has it on", ctx do
      update_reverse_site!(ctx.site, %{send_server_timing: true})
      configure_server_timing!(ctx, false)

      assert {:ok, %{status: 200} = response} =
               h1_request(ctx.http_port, "GET", "/timing", [{"Host", ctx.host}])

      assert values(response.headers, "server-timing") == []
    end
  end

  defp configure_server_timing!(ctx, value) do
    insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: "server timing",
      host_pattern: ctx.host,
      enabled: true,
      priority: 10,
      steps: [%{"plugin" => "configuration", "settings" => %{"send_server_timing" => value}}]
    })

    Pipelines.Engine.clear_cache(ctx.tenant.id)
  end

  # An h2c upstream that tells the test the `alternera-hops` values it got,
  # as `{:hops_upstream, protocol, values}`, and answers with them. Returns
  # its port.
  defp start_hops_h2_upstream! do
    parent = self()

    respond = fn conn ->
      protocol = conn |> Plug.Conn.get_http_protocol() |> to_string()
      hops = for {"alternera-hops", value} <- conn.req_headers, do: value
      send(parent, {:hops_upstream, protocol, hops})
      send(parent, {:h2_upstream_headers, conn.req_headers})
      Plug.Conn.send_resp(conn, 200, Enum.join([protocol | hops], " "))
    end

    {:ok, bandit} =
      Bandit.start_link(
        plug: {Alternera.ResponderPlug, respond},
        scheme: :http,
        port: 0,
        ip: {127, 0, 0, 1},
        thousand_island_options: [num_acceptors: 1]
      )

    on_exit(fn ->
      try do
        Supervisor.stop(bandit, :normal, 1_000)
      catch
        :exit, _ -> :ok
      end
    end)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    port
  end

  defp flush_hops_upstream do
    receive do
      {:hops_upstream, _protocol, _values} -> flush_hops_upstream()
    after
      0 -> :ok
    end
  end
end
