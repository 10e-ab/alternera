defmodule AlterneraProxy.Proxy.ReplayExecutorDirectTest do
  @moduledoc """
  `:direct` replay dials the upstream from the application host, so it passes
  the SSRF guard first and connects to what the guard answered with, keeping
  the URL's host for the `Host` header.
  """

  # async: false — the second case empties `:ssrf_connect_allowlist`, which
  # is VM-global application env (see `H1ConnectionSsrfTest`).
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.ReplayExecutor

  setup do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    test = self()

    spawn_link(fn ->
      case :gen_tcp.accept(listener, 5_000) do
        {:ok, sock} ->
          {:ok, request} = :gen_tcp.recv(sock, 0, 5_000)
          send(test, {:upstream_request, request})
          :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
          :gen_tcp.close(sock)

        {:error, _} ->
          :ok
      end
    end)

    on_exit(fn -> :gen_tcp.close(listener) end)
    %{port: port}
  end

  defp attrs(port) do
    %{
      method: "GET",
      url: "http://127.0.0.1:#{port}/direct",
      headers: [{"Accept", "*/*"}],
      body: nil,
      client_protocol: "HTTP/1.1",
      mode: :direct
    }
  end

  test "reaches an allowlisted upstream and names it in Host", ctx do
    assert {:ok, %{status: 200, body: "ok"}} =
             ReplayExecutor.replay(attrs(ctx.port), timeout: 5_000)

    assert_receive {:upstream_request, request}, 1_000
    assert request =~ "GET /direct HTTP/1.1"
    assert request =~ ~r/host: 127\.0\.0\.1:#{ctx.port}/i
  end

  describe "a reverse site's exchange" do
    @tenant_id "11111111-1111-1111-1111-111111111111"

    defp put_site(hostname, overrides) do
      entry =
        Map.merge(
          %{tenant_id: @tenant_id, host_header_policy: :preserve, hostname: hostname},
          overrides
        )

      :ets.insert(:reverse_proxy_vhosts, {hostname, entry})
      on_exit(fn -> :ets.delete(:reverse_proxy_vhosts, hostname) end)
    end

    defp site_attrs(url, headers) do
      %{
        method: "GET",
        url: url,
        headers: headers,
        body: nil,
        client_protocol: "HTTP/2",
        mode: :direct,
        direction: "reverse",
        tenant_id: @tenant_id
      }
    end

    defp upstream(port), do: %{scheme: :http, host: "127.0.0.1", port: port}

    test "goes to the site's upstream, keeping the path and the Host sent", ctx do
      put_site("direct-site.test", %{upstream: upstream(ctx.port)})
      attrs = site_attrs("https://direct-site.test/a?b=1", [{"Host", "direct-site.test"}])

      assert {:ok, %{status: 200}} = ReplayExecutor.replay(attrs, timeout: 5_000)

      assert_receive {:upstream_request, request}, 1_000
      assert request =~ "GET /a?b=1 HTTP/1.1"
      assert request =~ ~r/host: direct-site\.test\r\n/i
    end

    test "names the public host when no Host row is sent", ctx do
      put_site("direct-site.test", %{upstream: upstream(ctx.port)})
      attrs = site_attrs("https://direct-site.test/a", [])

      assert {:ok, %{status: 200}} = ReplayExecutor.replay(attrs, timeout: 5_000)

      assert_receive {:upstream_request, request}, 1_000
      assert request =~ ~r/host: direct-site\.test\r\n/i
    end

    test "a site that rewrites Host names the upstream", ctx do
      put_site("direct-site.test", %{
        upstream: upstream(ctx.port),
        host_header_policy: :rewrite
      })

      attrs = site_attrs("https://direct-site.test/a", [{"host", "direct-site.test"}])

      assert {:ok, %{status: 200}} = ReplayExecutor.replay(attrs, timeout: 5_000)

      assert_receive {:upstream_request, request}, 1_000
      assert request =~ ~r/host: 127\.0\.0\.1:#{ctx.port}\r\n/i
      refute request =~ "direct-site.test"
    end

    test "a URL with a scheme of no use is refused, not raised on", ctx do
      put_site("direct-site.test", %{upstream: upstream(ctx.port)})

      for url <- ["//direct-site.test/a", "ftp://direct-site.test/a"] do
        assert {:error, _message} = ReplayExecutor.replay(site_attrs(url, []), timeout: 5_000)
      end
    end

    test "an answer-only site has no upstream to send to" do
      put_site("direct-site.test", %{upstream: nil})
      attrs = site_attrs("https://direct-site.test/a", [])

      assert {:error, "This reverse site answers by itself" <> _} =
               ReplayExecutor.replay(attrs, timeout: 5_000)
    end

    test "another tenant's site is not used: the URL is dialled as typed", ctx do
      put_site("127.0.0.1", %{upstream: upstream(1), tenant_id: Ecto.UUID.generate()})
      attrs = site_attrs("http://127.0.0.1:#{ctx.port}/typed", [])

      assert {:ok, %{status: 200}} = ReplayExecutor.replay(attrs, timeout: 5_000)
      assert_receive {:upstream_request, request}, 1_000
      assert request =~ "GET /typed HTTP/1.1"
    end
  end

  test "ALTERNERA-PROXY-* headers are sent like any other", ctx do
    attrs = %{attrs(ctx.port) | headers: [{"ALTERNERA-PROXY-TEST-ID", "cart-42"}]}

    assert {:ok, %{status: 200}} = ReplayExecutor.replay(attrs, timeout: 5_000)

    assert_receive {:upstream_request, request}, 1_000
    assert request =~ "ALTERNERA-PROXY-TEST-ID: cart-42"
  end

  # INT-11 in docs/PROXY_SECURITY_REVIEW.md. The listener of `setup` answers
  # with a two-byte body.
  test "a response body over the limit ends the replay with an error", ctx do
    assert {:error, message} =
             ReplayExecutor.replay(attrs(ctx.port), timeout: 5_000, max_body_bytes: 1)

    assert message ==
             "Upstream error: the response body is larger than 1 bytes and was not read further"
  end

  test "an upstream the guard refuses is not dialed", ctx do
    previous = Application.get_env(:alternera_proxy, :ssrf_connect_allowlist, [])
    Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, [])
    on_exit(fn -> Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, previous) end)

    assert {:error, "Destination not permitted"} =
             ReplayExecutor.replay(attrs(ctx.port), timeout: 5_000)

    refute_receive {:upstream_request, _request}, 200
  end
end
