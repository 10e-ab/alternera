defmodule ReactiveProxy.Integration.ReverseProxyH1Test do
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

  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.ReverseProxyTestHelpers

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
      tenant: tenant,
      host: host,
      site: site
    }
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

    test "appends the client IP to an existing X-Forwarded-For chain", ctx do
      assert {:ok, %{status: 200}} =
               h1_request(ctx.http_port, "GET", "/fwd-chain", [
                 {"Host", ctx.host},
                 {"X-Forwarded-For", "203.0.113.7"}
               ])

      assert [raw] = upstream_requests(ctx.upstream)
      {_line, headers} = parse_h1_head(raw)

      chain =
        headers
        |> header_value("x-forwarded-for")
        |> String.split(",")
        |> Enum.map(&String.trim/1)

      assert chain == ["203.0.113.7", "127.0.0.1"]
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
end
