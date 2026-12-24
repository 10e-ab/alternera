defmodule Alternera.Integration.ReverseProxySessionResumptionTest do
  @moduledoc """
  TLS 1.3 session tickets on the reverse TLS listener
  (`Proxy.SecureIngress.SessionTickets`, "The reverse door").

  Two rules are under test. A ticket resumes only at the site that issued
  it: each site has a ticket key of its own, so one site's ticket does not
  decrypt at another, of the same tenant or another one. And a site that
  asks for a client certificate neither issues nor accepts a ticket: a
  resumed handshake exchanges no certificate.

  The client keeps its tickets by hand (`session_tickets: :manual`, the
  ticket arrives as a message and goes into `use_ticket:` on the next
  dial): OTP's own store keys them by server name for the whole node, and
  the cross-site test has to rename a ticket to offer it elsewhere.
  """

  # async: false — shared-mode sandbox so listener/recorder processes can reach
  # Repo + TrafficRepo, and the site cache and TLS listener are global.
  use Alternera.DataCase, async: false

  import Alternera.ReverseProxyTestHelpers

  alias Alternera.Proxy.SiteCache
  alias X509.Certificate.Extension

  @moduletag :integration
  @moduletag :reverse_proxy

  @timeout 5_000
  @ticket_wait_ms 3_000
  # How long a site that must issue no ticket is given to issue one.
  @no_ticket_wait_ms 500

  setup do
    upstream = start_upstream!()
    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()

    open_host = unique_hostname("open")
    {open_certificate, _fixture} = create_server_certificate!(tenant, hostname: open_host)

    open_site =
      create_reverse_site!(tenant,
        hostname: open_host,
        upstream_port: upstream.port,
        server_certificate_id: open_certificate.id
      )

    # A second open site, of another tenant.
    other_tenant = create_reverse_tenant!()
    other_host = unique_hostname("other")
    {other_certificate, _fixture} = create_server_certificate!(other_tenant, hostname: other_host)

    create_reverse_site!(other_tenant,
      hostname: other_host,
      upstream_port: upstream.port,
      server_certificate_id: other_certificate.id
    )

    mtls_host = unique_hostname("mtls")
    {mtls_certificate, _fixture} = create_server_certificate!(tenant, hostname: mtls_host)

    ca = new_ca("Partner CA")

    mtls_site =
      create_reverse_site!(tenant,
        hostname: mtls_host,
        upstream_port: upstream.port,
        server_certificate_id: mtls_certificate.id
      )

    mtls_site =
      update_reverse_site!(mtls_site, %{client_certificate: :required, client_ca_pem: ca.pem})

    %{
      open_site: open_site,
      mtls_site: mtls_site,
      ca: ca,
      upstream: upstream,
      tls_port: listeners.tls_port,
      open_host: open_host,
      other_host: other_host,
      mtls_host: mtls_host,
      client: issue(ca, "/O=Acme/CN=orders", ["orders.acme.test"])
    }
  end

  test "a second connection to a site that asks for no client certificate resumes", ctx do
    assert {:ok, first} = connect(ctx, ctx.open_host)
    refute resumed?(first)
    assert {:ok, %{status: 200}} = get(first, ctx.open_host)
    ticket = await_ticket!()
    :ssl.close(first)

    assert {:ok, second} = connect(ctx, ctx.open_host, use_ticket: [ticket])

    assert resumed?(second),
           "the second connection made a full handshake: is the ticket tracker on the connection?"

    assert {:ok, %{status: 200}} = get(second, ctx.open_host)
    :ssl.close(second)

    assert length(upstream_requests(ctx.upstream)) == 2
  end

  test "a ticket does not resume at another site, here another tenant's", ctx do
    assert {:ok, first} = connect(ctx, ctx.open_host)
    assert {:ok, %{status: 200}} = get(first, ctx.open_host)
    ticket = await_ticket!()
    :ssl.close(first)

    # OTP's client refuses to offer a ticket under another server name
    # (`ticket_for_other_SNI`); renamed, as a client that wants to would.
    renamed = %{ticket | sni: String.to_charlist(ctx.other_host)}

    assert {:ok, second} = connect(ctx, ctx.other_host, use_ticket: [renamed])

    refute resumed?(second),
           "a ticket issued by one site resumed at another: are the ticket keys per site?"

    # A full handshake, so the other site showed its own certificate.
    assert {:ok, der} = :ssl.peercert(second)

    assert der |> X509.Certificate.from_der!() |> X509.Certificate.subject() |> inspect() =~
             ctx.other_host

    assert {:ok, %{status: 200}} = get(second, ctx.other_host)
    :ssl.close(second)

    # The ticket still resumes where it was issued.
    assert {:ok, third} = connect(ctx, ctx.open_host, use_ticket: [ticket])
    assert resumed?(third)
    :ssl.close(third)
  end

  @tag capture_log: true
  test "an open site's ticket does not open a site that requires a client certificate", ctx do
    assert {:ok, first} = connect(ctx, ctx.open_host)
    assert {:ok, %{status: 200}} = get(first, ctx.open_host)
    ticket = await_ticket!()
    :ssl.close(first)

    # OTP's client refuses to offer a ticket under another server name
    # (`ticket_for_other_SNI`). That is the client's own check and binds no
    # one else, so the ticket is renamed as a hostile client would.
    assert %{sni: _issued_for} = ticket
    ticket = %{ticket | sni: String.to_charlist(ctx.mtls_host)}

    # Under TLS 1.3 the client's handshake completes before the server has
    # looked for a client certificate, so the refusal can arrive on the
    # request instead of on the connect. Only the server's alert counts as
    # one: an option error would mean the ticket was never offered.
    case connect(ctx, ctx.mtls_host, use_ticket: [ticket]) do
      {:error, {:tls_alert, _alert}} ->
        :ok

      {:ok, socket} ->
        refute resumed?(socket),
               "a site that requires a client certificate resumed with another site's ticket"

        assert {:error, _reason} = get(socket, ctx.mtls_host)
        :ssl.close(socket)
    end

    assert length(upstream_requests(ctx.upstream)) == 1,
           "the site that requires a client certificate served a client that sent none"
  end

  # The site's own ticket, so its key is no obstacle: the site's setting is.
  @tag capture_log: true
  test "a ticket from before a site asked for a client certificate no longer opens it", ctx do
    assert {:ok, first} = connect(ctx, ctx.open_host)
    assert {:ok, %{status: 200}} = get(first, ctx.open_host)
    ticket = await_ticket!()
    :ssl.close(first)

    update_reverse_site!(ctx.open_site, %{
      client_certificate: :required,
      client_ca_pem: ctx.ca.pem
    })

    :ok = SiteCache.refresh()

    case connect(ctx, ctx.open_host, use_ticket: [ticket]) do
      {:error, {:tls_alert, _alert}} ->
        :ok

      {:ok, socket} ->
        refute resumed?(socket),
               "a site that now requires a client certificate resumed an older ticket"

        assert {:error, _reason} = get(socket, ctx.open_host)
        :ssl.close(socket)
    end

    assert length(upstream_requests(ctx.upstream)) == 1
  end

  describe "TLS 1.2 session reuse" do
    # A reused TLS 1.2 session exchanges no certificate either. The paused
    # handshake names `verify` only at the continue, after OTP has decided
    # on reuse, so the listener switches it off itself.
    @tag capture_log: true
    test "a site that requires a client certificate verifies every TLS 1.2 connection", ctx do
      client = [
        cert: ctx.client.der,
        key: {:ECPrivateKey, X509.PrivateKey.to_der(ctx.client.key)}
      ]

      assert {:ok, first} = connect_tls12(ctx, ctx.mtls_host, client)
      assert {:ok, %{status: 200}} = get(first, ctx.mtls_host)
      session = session(first)
      :ssl.close(first)

      # The session is not reused while the certificate is still good...
      assert {:ok, second} = connect_tls12(ctx, ctx.mtls_host, client ++ [reuse_session: session])
      refute resumed?(second)
      assert {:ok, %{status: 200}} = get(second, ctx.mtls_host)
      :ssl.close(second)

      # ...so it opens nothing once the certificate's CA has left the bundle.
      other = new_ca("Replacement CA")
      update_reverse_site!(ctx.mtls_site, %{client_ca_pem: other.pem})
      :ok = SiteCache.refresh()

      for offer <- [client ++ [reuse_session: session], [reuse_session: session]] do
        case connect_tls12(ctx, ctx.mtls_host, offer) do
          {:error, {:tls_alert, _alert}} ->
            :ok

          {:ok, socket} ->
            refute resumed?(socket)
            assert {:error, _reason} = get(socket, ctx.mtls_host)
            :ssl.close(socket)
        end
      end

      assert length(upstream_requests(ctx.upstream)) == 2
    end

    test "a site that asks for no client certificate still reuses a TLS 1.2 session", ctx do
      assert {:ok, first} = connect_tls12(ctx, ctx.open_host)
      assert {:ok, %{status: 200}} = get(first, ctx.open_host)
      session = session(first)
      :ssl.close(first)

      assert {:ok, second} = connect_tls12(ctx, ctx.open_host, reuse_session: session)
      assert resumed?(second)
      assert {:ok, %{status: 200}} = get(second, ctx.open_host)
      :ssl.close(second)
    end
  end

  # Early data is the only thing a replayed ticket could replay: a request
  # sent as 0-RTT with a ticket must never reach the site.
  test "a request sent as early data is not served", ctx do
    assert {:ok, first} = connect(ctx, ctx.open_host)
    assert {:ok, %{status: 200}} = get(first, ctx.open_host)
    ticket = await_ticket!()
    :ssl.close(first)

    assert {:new_session_ticket, _lifetime, _age_add, _nonce, _ticket, extensions} =
             ticket.ticket

    refute Map.has_key?(extensions, :early_data),
           "the listener's tickets allow 0-RTT early data: #{inspect(extensions)}"

    early = build_h1_request("GET", "/early", [{"Host", ctx.open_host}])

    # OTP's client holds back early data its ticket does not allow, so the
    # ticket is altered to claim an allowance, as a hostile client would
    # alter it. The listener must reject the early data and serve nothing.
    {:new_session_ticket, lifetime, age_add, nonce, opaque, extensions} = ticket.ticket
    allowance = Map.put(extensions, :early_data, {:early_data_indication_nst, 16_384})

    forged = %{
      ticket
      | ticket: {:new_session_ticket, lifetime, age_add, nonce, opaque, allowance}
    }

    assert {:ok, socket} = connect(ctx, ctx.open_host, use_ticket: [forged], early_data: early)
    assert_receive {:ssl, ^socket, {:early_data, :rejected}}, @timeout

    assert {:error, _nothing_answered} =
             recv_http_response(%{transport: :ssl, socket: socket}, timeout: 500)

    :ssl.close(socket)

    assert ["GET / " <> _the_first_request] = upstream_requests(ctx.upstream)
  end

  test "a site that requires a client certificate issues no ticket and verifies every time",
       ctx do
    client = [
      cert: ctx.client.der,
      key: {:ECPrivateKey, X509.PrivateKey.to_der(ctx.client.key)}
    ]

    for _connection <- 1..2 do
      assert {:ok, socket} = connect(ctx, ctx.mtls_host, client)
      refute resumed?(socket)
      assert {:ok, %{status: 200}} = get(socket, ctx.mtls_host)
      refute_receive {:ssl, :session_ticket, _ticket}, @no_ticket_wait_ms
      :ssl.close(socket)
    end
  end

  # ── client helpers ─────────────────────────────────────────────────────

  defp connect(ctx, host, extra_ssl_opts \\ []) do
    :ssl.connect(
      ~c"127.0.0.1",
      ctx.tls_port,
      [
        versions: [:"tlsv1.3"],
        verify: :verify_none,
        server_name_indication: String.to_charlist(host),
        alpn_advertised_protocols: ["http/1.1"],
        session_tickets: :manual,
        mode: :binary,
        active: false
      ] ++ extra_ssl_opts,
      @timeout
    )
  end

  defp connect_tls12(ctx, host, extra_ssl_opts \\ []) do
    :ssl.connect(
      ~c"127.0.0.1",
      ctx.tls_port,
      [
        versions: [:"tlsv1.2"],
        verify: :verify_none,
        server_name_indication: String.to_charlist(host),
        alpn_advertised_protocols: ["http/1.1"],
        mode: :binary,
        active: false
      ] ++ extra_ssl_opts,
      @timeout
    )
  end

  # What a TLS 1.2 client keeps of a session to offer it again.
  defp session(socket) do
    {:ok, [session_id: id, session_data: data]} =
      :ssl.connection_information(socket, [:session_id, :session_data])

    {id, data}
  end

  defp resumed?(socket) do
    {:ok, [session_resumption: resumed]} =
      :ssl.connection_information(socket, [:session_resumption])

    resumed
  end

  defp get(socket, host) do
    with :ok <- :ssl.send(socket, build_h1_request("GET", "/", [{"Host", host}])) do
      recv_http_response(%{transport: :ssl, socket: socket}, timeout: @timeout)
    end
  end

  defp await_ticket! do
    receive do
      {:ssl, :session_ticket, ticket} -> ticket
    after
      @ticket_wait_ms ->
        flunk("no NewSessionTicket within #{@ticket_wait_ms}ms: the reverse listener issues none")
    end
  end

  defp new_ca(name) do
    key = X509.PrivateKey.new_ec(:secp256r1)
    cert = X509.Certificate.self_signed(key, "/CN=#{name}", template: :root_ca)
    %{key: key, cert: cert, pem: X509.Certificate.to_pem(cert)}
  end

  defp issue(ca, subject, dns_names) do
    key = X509.PrivateKey.new_ec(:secp256r1)

    cert =
      key
      |> X509.PublicKey.derive()
      |> X509.Certificate.new(subject, ca.cert, ca.key,
        extensions: [subject_alt_name: Extension.subject_alt_name(dns_names)]
      )

    %{key: key, der: X509.Certificate.to_der(cert)}
  end
end
