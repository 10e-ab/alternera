defmodule AlterneraProxy.Integration.ForwardProxyH1AuthRateLimitTest do
  @moduledoc """
  The failed-auth limiter on HTTP/1.1 requests of the forward port.

  `CONNECT` and h2c turn a source over the failure threshold away before its
  credential is verified (see `ForwardProxyH2cAuthTest`). An absolute-form
  HTTP/1.1 request verified the credential first and consulted the limiter
  only to choose between 407 and 429, so a blocked source kept getting its
  guesses checked and a correct one was served. These cases pin both legs to
  the order the other entry points use: blocked source, 429, nothing verified
  and nothing forwarded.

  Each case serves the same request before the block, so the 429 cannot be
  satisfied by a listener that refuses everything.
  """

  # async: false — starts the forward listener (its bound port is a global
  # :persistent_term) and drives the global AuthRateLimiter.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.SecureIngressTestHelpers
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.AuthRateLimiter
  alias AlterneraProxy.Test.MtlsFixtures

  @moduletag :integration
  @moduletag :secure_ingress
  @moduletag :use_traffic_repo
  @moduletag timeout: 60_000

  setup do
    configure_endpoint_cert!()
    put_boot_feature(:secure_ingress, true)

    upstream = start_plain_upstream!("auth-rate-limit-upstream-ok")
    tenant = create_tenant()
    proxy_user = create_proxy_user(tenant, %{auth_methods: [:password], auth_match: :any})

    # Empties the limiter, now and on exit.
    %{port: port} = start_forward_proxy!()

    %{
      port: port,
      upstream: upstream,
      auth: basic_auth_header(proxy_user.username, proxy_user.__metadata__[:plaintext_password])
    }
  end

  @tag :capture_log
  test "the plain leg answers 429 to a blocked source that presents a credential", ctx do
    assert plain_get(ctx, "/plain-before-block") =~ "HTTP/1.1 200",
           "baseline: the credential is served before the source is blocked"

    block_source!()
    hits = :counters.get(ctx.upstream.hits, 1)

    response = plain_get(ctx, "/plain-blocked")

    assert response =~ "HTTP/1.1 429",
           "a blocked source must not have its credential checked, got: #{inspect(response)}"

    assert :counters.get(ctx.upstream.hits, 1) == hits,
           "a request from a blocked source must not be forwarded"
  end

  @tag :capture_log
  test "the TLS leg answers 429 to a blocked source that presents a credential", ctx do
    assert tls_get(ctx, "/tls-before-block") =~ "HTTP/1.1 200",
           "baseline: the credential is served before the source is blocked"

    block_source!()
    hits = :counters.get(ctx.upstream.hits, 1)

    response = tls_get(ctx, "/tls-blocked")

    assert response =~ "HTTP/1.1 429",
           "a blocked source must not have its credential checked, got: #{inspect(response)}"

    assert :counters.get(ctx.upstream.hits, 1) == hits,
           "a request from a blocked source must not be forwarded"
  end

  ## ── helpers ────────────────────────────────────────────────────────────

  # Every harness client connects from 127.0.0.1.
  defp block_source! do
    Enum.each(1..25, fn _ -> AuthRateLimiter.record_failure("127.0.0.1") end)
    assert AuthRateLimiter.blocked?("127.0.0.1"), "precondition: the IP is rate limited"
  end

  defp plain_get(ctx, path) do
    sock = tcp_connect!(ctx.port)
    :ok = :gen_tcp.send(sock, absolute_get(ctx.upstream.port, path, [ctx.auth]))
    response = recv_until_closed(sock, <<>>)
    :gen_tcp.close(sock)
    response
  end

  defp tls_get(ctx, path) do
    assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :none, alpn: ["http/1.1"])
    response = request!(sock, absolute_get(ctx.upstream.port, path, [ctx.auth]))
    :ssl.close(sock)
    response
  end

  # The request says `Connection: close`, so the proxy ends every answer by
  # closing.
  defp recv_until_closed(sock, acc) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} -> recv_until_closed(sock, acc <> bytes)
      {:error, _reason} -> acc
    end
  end
end
