defmodule AlterneraProxy.Integration.SecureIngressSessionResumptionTest do
  @moduledoc """
  TLS 1.3 session-ticket resumption on the secure forward-proxy ingress
  (feature 029 rider — `Proxy.SecureIngress.SessionTickets`).

  The interesting property under test: a RESUMED handshake skips the
  certificate exchange on the wire, yet `stateless_with_cert` restores the
  original leaf into the session — so the fingerprint auth path must behave
  exactly as on a full handshake. That covers both directions:

    * a resumed connection is attributed to the cert's proxy user with no
      credentials presented (proxied 200, the suite's attribution proof);
    * a ticket in the client's hand does NOT outlive revocation (FR-011):
      the store is re-consulted per connection, so a deactivated
      registration is refused even on a ticket-resumed handshake.

  Client side uses `session_tickets: :manual` (`{:ssl, :session_ticket, t}`
  delivered to the test process, explicit `use_ticket:` on the second dial)
  — deterministic, unlike the `:auto` store which keys tickets by hostname
  across all listeners the node has ever talked to.
  """

  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.SecureIngressTestHelpers
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.AuthRateLimiter
  alias AlterneraProxy.Test.MtlsFixtures

  @moduletag :integration
  @moduletag :secure_ingress
  @moduletag timeout: 120_000

  @ticket_wait_ms 3_000

  setup do
    configure_endpoint_cert!()
    put_boot_feature(:secure_ingress, true)
    AuthRateLimiter.clear_all()

    upstream = start_plain_upstream!("resumption-upstream-ok")

    tenant = create_tenant()

    proxy_user =
      create_proxy_user(tenant, %{auth_methods: [:client_cert], auth_match: :any})

    registration = register_cert!(tenant, proxy_user)
    refresh_cert_store!()

    %{port: port} = start_forward_proxy!()

    %{
      port: port,
      upstream: upstream,
      tenant: tenant,
      proxy_user: proxy_user,
      registration: registration
    }
  end

  describe "resumed connections keep the cert identity" do
    test "second connection resumes AND is attributed to the cert user", ctx do
      # ── conn 1: full handshake, collect a ticket ─────────────────────
      assert {:ok, sock1} = resumable_client(ctx.port)

      {:ok, info1} = :ssl.connection_information(sock1, [:session_resumption, :protocol])
      assert info1[:protocol] == :"tlsv1.3"
      assert info1[:session_resumption] == false

      resp1 = request!(sock1, absolute_get(ctx.upstream.port, "/full-handshake"))

      assert String.starts_with?(resp1, "HTTP/1.1 200"),
             "baseline full-handshake cert auth must serve, got: #{inspect(resp1)}"

      ticket = await_ticket!()
      :ssl.close(sock1)

      # ── conn 2: resume with the ticket ───────────────────────────────
      assert {:ok, sock2} = resumable_client(ctx.port, use_ticket: [ticket])

      {:ok, info2} = :ssl.connection_information(sock2, [:session_resumption])

      assert info2[:session_resumption] == true,
             "the second connection must actually RESUME (tracker wired?), got: #{inspect(info2)}"

      # No Proxy-Authorization anywhere: a proxied 200 is the suite's proof
      # that the connection is authenticated — here necessarily via the
      # cert restored from the ticket.
      resp2 = request!(sock2, absolute_get(ctx.upstream.port, "/resumed"))

      assert String.starts_with?(resp2, "HTTP/1.1 200"),
             "a resumed connection must carry the cert identity, got: #{inspect(resp2)}"

      assert resp2 =~ ctx.upstream.body
      :ssl.close(sock2)
    end

    test "a ticket does NOT outlive revocation (FR-011)", ctx do
      # Full handshake, pocket a ticket while the registration is active.
      assert {:ok, sock1} = resumable_client(ctx.port)
      resp1 = request!(sock1, absolute_get(ctx.upstream.port, "/pre-revoke"))
      assert String.starts_with?(resp1, "HTTP/1.1 200")

      ticket = await_ticket!()
      :ssl.close(sock1)

      deactivate_registration!(ctx.registration, ctx.tenant)

      # The ticket still resumes the TLS session (that is pure crypto), but
      # the per-connection store lookup must refuse service — never serve a
      # deactivated registration from a cached ticket.
      hits_before = :counters.get(ctx.upstream.hits, 1)

      case resumable_client(ctx.port, use_ticket: [ticket]) do
        {:error, reason} ->
          refute reason == :econnrefused

        {:ok, sock2} ->
          # This branch is only meaningful if the ticket actually resumed —
          # otherwise the refusal below would prove nothing about FR-011.
          {:ok, info} = :ssl.connection_information(sock2, [:session_resumption])

          assert info[:session_resumption] == true,
                 "the revocation probe must ride a RESUMED handshake, got: #{inspect(info)}"

          result = try_request(sock2, absolute_get(ctx.upstream.port, "/must-not-serve"))
          :ssl.close(sock2)

          assert match?({:error, _}, result),
                 "a deactivated cert must be refused even on a ticket-resumed " <>
                   "connection (FR-011), got: #{inspect(result)}"
      end

      assert :counters.get(ctx.upstream.hits, 1) == hits_before,
             "a refused resumed connection must never contact the upstream"
    end
  end

  # ── client helpers ─────────────────────────────────────────────────────

  defp resumable_client(port, extra_ssl_opts \\ []) do
    MtlsFixtures.mtls_client(port,
      identity: :client,
      alpn: ["http/1.1"],
      ssl_opts: [versions: [:"tlsv1.3"], session_tickets: :manual] ++ extra_ssl_opts
    )
  end

  defp await_ticket! do
    receive do
      {:ssl, :session_ticket, ticket} -> ticket
    after
      @ticket_wait_ms ->
        flunk(
          "no NewSessionTicket within #{@ticket_wait_ms}ms — the listener's " <>
            "session-ticket tracker is not issuing tickets"
        )
    end
  end

  # Registration, raw-HTTP and upstream helpers come from
  # AlterneraProxy.SecureIngressTestHelpers (shared with the sibling
  # secure-ingress suites).
end
