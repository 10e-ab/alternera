defmodule AlterneraProxy.Integration.UpstreamMtlsHandshakeTest do
  @moduledoc """
  T005 — end-to-end handshake + TLS 1.3 late-rejection behavior through
  the real H1 dial path
  (specs/028-upstream-mtls-client/contracts/identity_selection.md §3–§4,
  behavioral tests 3–4; research R2/R3).

  Uses `MtlsFixtures.mtls_server/1`: a real `:ssl` listener whose
  `verify_peer + fail_if_no_peer_cert + cacerts:[client root]` setup makes
  success PROOF that the leaf AND intermediate crossed the wire.

  The rejection cases are the reason this feature is subtle: under TLS 1.3
  the client's `:ssl.connect` returns `{:ok, socket}` for a handshake the
  server fatally rejects (client auth completes after the client's
  Finished). Without the post-handshake alert drain, that socket enters
  the pool and dies mid-request as an unclassified `:closed`. These tests
  pin the required behavior: classified failure at DIAL time, no pooled
  zombie, no retry churn.

  Written TDD-first: RED until T007–T013.
  """
  use AlterneraProxy.DataCase, async: false

  @moduletag :integration

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Proxy.Streaming.{H1Connection, H1ConnectionPool}
  alias AlterneraProxy.Proxy.Streaming.H2ConnectionHolder
  alias AlterneraProxy.SSL.UpstreamClientCertificate
  alias AlterneraProxy.Test.MtlsFixtures
  alias AlterneraProxy.TestHelpers

  setup do
    fx = MtlsFixtures.fixtures()
    tenant = TestHelpers.create_tenant()

    # Our in-test server's root isn't in the system trust store — skip
    # OUR verification of IT for localhost. This also makes every test
    # here exercise the "skip-list host + client identity" combination
    # end to end (contracts/identity_selection.md §2).
    {:ok, tenant} =
      Tenant.update(
        tenant,
        %{ssl_skip_verification_hostnames: ["localhost"]},
        authorize?: false
      )

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    on_exit(fn ->
      H1ConnectionPool.stop_tenant(tenant.id)
    end)

    {:ok, fx: fx, tenant: tenant}
  end

  defp create_identity!(ctx, overrides) do
    params =
      Map.merge(
        %{
          name: "handshake-#{System.unique_integer([:positive])}",
          cert_pem: ctx.fx.client.cert_pem,
          chain_pem: ctx.fx.client.chain_pem,
          key_pem: ctx.fx.client.key_pem_plain,
          host_patterns: ["localhost"]
        },
        overrides
      )

    UpstreamClientCertificate
    |> Ash.Changeset.for_create(:create, params, tenant: ctx.tenant.id, authorize?: false)
    |> Ash.create!()
  end

  # One GET through the pool; returns {:ok, status} | {:error, reason}.
  defp get_through_pool(tenant_id, port, fingerprint) do
    acquire_opts = [size: 1, client_identity_fp: fingerprint]

    with {:ok, pool} <-
           H1ConnectionPool.acquire(tenant_id, "localhost", port, :https, acquire_opts) do
      H1ConnectionPool.transaction(pool, fn conn ->
        with {:ok, conn} <-
               H1Connection.send_request_head(
                 conn,
                 "GET / HTTP/1.1\r\n",
                 "host: localhost\r\nconnection: close\r\n\r\n"
               ),
             {:ok, conn} <- H1Connection.send_body_eof(conn, nil),
             {:ok, status, _headers, _raw, conn} <- H1Connection.recv_response_head(conn) do
          # connection: close → don't return the conn to the pool.
          _ = H1Connection.close(conn)
          {:close, status}
        else
          {:error, reason, _conn} -> {:error, reason}
        end
      end)
    end
  end

  defp assert_classified_rejection(reason, fingerprint) do
    rendered = inspect(reason)

    assert rendered =~ "client_cert_rejected",
           "expected a classified :client_cert_rejected error, got: #{rendered}"

    assert rendered =~ String.slice(fingerprint, 0, 12),
           "classified error must carry the identity fingerprint, got: #{rendered}"
  end

  test "(a) demanding upstream + full chain: 200, server saw the leaf CN", ctx do
    create_identity!(ctx, %{})
    fp = ctx.fx.client.fingerprint_sha256

    srv = MtlsFixtures.mtls_server()
    on_exit(srv.stop)

    assert {:ok, 200} = get_through_pool(ctx.tenant.id, srv.port, fp)

    assert [{:handshake_ok, peer_der}] = srv.events.()
    assert MtlsFixtures.cert_cn(peer_der) == MtlsFixtures.cert_cn(ctx.fx.client.cert_der)
  end

  test "(b) leaf without its intermediate: dial fails CLASSIFIED, despite TLS 1.3 accepting the connect",
       ctx do
    # Stored identity has no chain — against a root-only-trust server the
    # rejection arrives AFTER the client-side handshake "succeeds".
    create_identity!(ctx, %{chain_pem: nil})
    fp = ctx.fx.client.fingerprint_sha256

    srv = MtlsFixtures.mtls_server()
    on_exit(srv.stop)

    assert {:error, reason} = get_through_pool(ctx.tenant.id, srv.port, fp)
    assert_classified_rejection(reason, fp)

    # The server records its side of the handshake after ours has already
    # failed, so the event can trail the client's classification.
    TestHelpers.assert_eventually(fn -> assert [{:handshake_error, _}] = srv.events.() end)
  end

  test "(c) rejecting upstream: every attempt fails identically and immediately — no pooled zombie, no retry churn",
       ctx do
    create_identity!(ctx, %{})
    fp = ctx.fx.client.fingerprint_sha256

    # Server trusts the WRONG root — valid chain, rejected identity.
    srv = MtlsFixtures.mtls_server(trust: :wrong_root)
    on_exit(srv.stop)

    for _attempt <- 1..3 do
      assert {:error, reason} = get_through_pool(ctx.tenant.id, srv.port, fp)
      assert_classified_rejection(reason, fp)
    end

    # Exactly one server-side handshake per attempt: a classified
    # rejection must NOT trigger the pool's fresh-worker retry
    # (deterministic failure churn), and no connection may linger.
    # The last attempt's server-side event can trail its client-side failure.
    events =
      TestHelpers.assert_eventually(fn ->
        events = srv.events.()
        assert length(events) == 3
        events
      end)

    assert Enum.all?(events, &match?({:handshake_error, _}, &1))
  end

  test "(d) upstream that never requests a cert: identity attached, plain success", ctx do
    create_identity!(ctx, %{})
    fp = ctx.fx.client.fingerprint_sha256

    srv = MtlsFixtures.mtls_server(client_auth: :none)
    on_exit(srv.stop)

    assert {:ok, 200} = get_through_pool(ctx.tenant.id, srv.port, fp)

    # Harmless: nothing was presented because nothing was requested.
    assert [{:handshake_ok, :no_peercert}] = srv.events.()
  end

  test "control: no identity configured — never misattributed to an identity (FR-006)", ctx do
    # No cert created. Demanding server → the upstream rejects us (no cert
    # to send). The failure must NOT be classified as client_cert_rejected —
    # there was no identity to attribute it to. (It IS classified as
    # :client_cert_required — see the dedicated test below.)
    srv = MtlsFixtures.mtls_server()
    on_exit(srv.stop)

    assert {:error, reason} = get_through_pool(ctx.tenant.id, srv.port, nil)
    refute inspect(reason) =~ "client_cert_rejected"

    # And a non-demanding server works fine without any identity.
    srv2 = MtlsFixtures.mtls_server(client_auth: :none)
    on_exit(srv2.stop)

    assert {:ok, 200} = get_through_pool(ctx.tenant.id, srv2.port, nil)
    assert [{:handshake_ok, :no_peercert}] = srv2.events.()
  end

  describe "identity-less dial to a cert-demanding upstream (chip follow-up)" do
    # TLS 1.3 delivers the server's `certificate_required` alert AFTER
    # :ssl.connect returns — with no identity presented the 028 drain did
    # not engage, so the failure used to surface late (exchange timeout)
    # and unclassified (raw tls_alert / :closed / :einval, timing-
    # dependent; observed live at ~15s against `openssl s_server -Verify 2`).
    # Contract now: FAST, classified `{:client_cert_required, host}`, and
    # non-retryable (one server-side handshake per attempt).

    test "H1: fails fast, classified client_cert_required, no retry churn", ctx do
      srv = MtlsFixtures.mtls_server()
      on_exit(srv.stop)

      for _attempt <- 1..3 do
        {elapsed_us, result} =
          :timer.tc(fn -> get_through_pool(ctx.tenant.id, srv.port, nil) end)

        assert {:error, reason} = result

        assert match?({:client_cert_required, "localhost"}, reason) or
                 inspect(reason) =~ "client_cert_required",
               "expected {:client_cert_required, host}, got: #{inspect(reason)}"

        assert elapsed_us < 2_000_000,
               "expected a fast classified failure, took #{div(elapsed_us, 1000)}ms"
      end

      # The last attempt's server-side event can trail its client-side failure.
      events =
        TestHelpers.assert_eventually(fn ->
          events = srv.events.()
          assert length(events) == 3
          events
        end)

      assert Enum.all?(events, &match?({:handshake_error, _}, &1))
    end

    test "H2 connector: same classification through the holder acquire", ctx do
      # ALPN h2 is selected in the ServerHello — BEFORE the server rejects
      # the missing client cert — so the connector reaches its
      # preface/SETTINGS phase and the alert surfaces there.
      srv = MtlsFixtures.mtls_server(alpn: ["h2"])
      on_exit(srv.stop)

      {elapsed_us, result} =
        :timer.tc(fn ->
          H2ConnectionHolder.acquire(
            ctx.tenant.id,
            "localhost",
            srv.port,
            :https,
            connect_timeout_ms: 5_000
          )
        end)

      assert {:error, reason} = result

      assert match?({:client_cert_required, "localhost"}, reason) or
               inspect(reason) =~ "client_cert_required",
             "expected {:client_cert_required, host}, got: #{inspect(reason)}"

      assert elapsed_us < 2_000_000,
             "expected a fast classified failure, took #{div(elapsed_us, 1000)}ms"
    end
  end
end
