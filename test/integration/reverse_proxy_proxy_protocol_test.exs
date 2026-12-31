defmodule Alternera.Integration.ReverseProxyProxyProtocolTest do
  @moduledoc """
  The client's address behind a load balancer, on both reverse listeners
  (`ReverseProxy.Listener.resolve_client_ip/2`): with `proxy_protocol: true`
  it is the source of the PROXY protocol v1 header a connection starts with,
  and everything that reads an address uses it: the per-address connection
  limit, the recording, `X-Forwarded-For`, the block after failed sign-ins
  and a client that signs in by address. Off, which is the default and does
  not follow the forward port's `proxy_protocol_enabled`, a header is refused
  as the bytes that are no request it is.

  Every client here connects from 127.0.0.1, as every client behind one
  balancer connects from the balancer.
  """

  # async: false — the reverse listeners, their settings and the per-address
  # limit are the node's.
  use Alternera.DataCase, async: false

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import Alternera.ReverseProxyTestHelpers

  import Alternera.TestHelpers,
    only: [assert_eventually: 1, create_client: 2, create_proxy_ip: 3]

  alias Alternera.Accounts.ClientApiKey
  alias Alternera.Proxy.ConnectionAdmission
  alias Alternera.TrafficRepo

  @one "203.0.113.7"
  @other "203.0.113.8"
  @balancer "127.0.0.1"

  setup do
    listeners = start_reverse_listeners!()
    put_reverse_proxy_config(proxy_protocol: true)

    tenant = create_reverse_tenant!()
    upstream = start_upstream!(keep_alive: true)
    host = unique_hostname("balanced")
    {certificate, _fixture} = create_server_certificate!(tenant, hostname: host)

    site =
      create_reverse_site!(tenant,
        hostname: host,
        upstream_port: upstream.port,
        server_certificate_id: certificate.id
      )

    %{
      plain: listeners.http_port,
      tls: listeners.tls_port,
      tenant: tenant,
      upstream: upstream,
      host: host,
      site: site
    }
  end

  for door <- [:plain, :tls] do
    describe "the #{door} listener" do
      @describetag door: door

      test "takes the client's address from the header", ctx do
        client = open!(ctx, header(@one))
        assert {:ok, %{status: 200}} = get(ctx, client, "/named")

        assert forwarded_for(ctx) == [@one]
        assert_recorded_from(ctx, "/named", @one)
      end

      test "takes an IPv6 address from the header", ctx do
        client = open!(ctx, "PROXY TCP6 2001:DB8::1 2001:db8::2 56324 443\r\n")
        assert {:ok, %{status: 200}} = get(ctx, client, "/six")

        assert forwarded_for(ctx) == ["2001:db8::1"]
      end

      test "serves a connection without a header under its own address", ctx do
        client = open!(ctx, "")
        assert {:ok, %{status: 200}} = get(ctx, client, "/bare")

        assert forwarded_for(ctx) == [@balancer]
        assert_recorded_from(ctx, "/bare", @balancer)
      end

      test "serves a connection whose header names no client under its own address", ctx do
        client = open!(ctx, "PROXY UNKNOWN\r\n")
        assert {:ok, %{status: 200}} = get(ctx, client, "/unknown")

        assert forwarded_for(ctx) == [@balancer]
      end

      @tag capture_log: true
      test "closes a connection with a malformed header, answering nothing", ctx do
        for line <- ["PROXY TCP4 not-an-ip 10.0.0.1 1 2\r\n", "PROXY nonsense\r\n"] do
          {:ok, socket} = connect(port(ctx))
          :ok = :gen_tcp.send(socket, line <> "GET / HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n")

          # Closed with bytes unread, so the client may see a reset.
          assert {:error, reason} = :gen_tcp.recv(socket, 0, 5_000)
          assert reason in [:closed, :econnreset]
        end

        assert upstream_request_count(ctx.upstream) == 0
      end

      @tag capture_log: true
      test "counts the clients behind one balancer apart", ctx do
        limit_connections_per_address(1)

        first = open!(ctx, header(@one))
        assert {:ok, %{status: 200}} = get(ctx, first, "/first")

        # The same client again is over its limit; another one is not.
        assert {:error, _closed} =
                 with({:ok, again} <- open(ctx, header(@one)), do: get(ctx, again, "/again"))

        second = open!(ctx, header(@other))
        assert {:ok, %{status: 200}} = get(ctx, second, "/second")

        # The slot comes back with the connection, under the same address.
        close_client(first)

        assert_eventually(fn ->
          assert {:ok, again} = open(ctx, header(@one))
          assert {:ok, %{status: 200}} = get(ctx, again, "/after")
          close_client(again)
        end)
      end

      @tag capture_log: true
      test "believes no header with the setting off, whatever the forward port's says", ctx do
        put_reverse_proxy_config(proxy_protocol: false)
        put_forward_setting(true)

        result = with {:ok, client} <- open(ctx, header(@one)), do: get(ctx, client, "/forged")

        refute match?({:ok, %{status: 200}}, result)
        assert upstream_request_count(ctx.upstream) == 0
      end
    end
  end

  # With session tickets on, the listener reads the ClientHello itself and
  # puts it back; with them off `:ssl` is the first to read what the header
  # reader put back.
  @tag door: :tls
  test "a TLS connection without a header is served with session tickets off too", ctx do
    put_reverse_proxy_config(session_resumption: false)

    client = open!(ctx, "")
    assert {:ok, %{status: 200}} = get(ctx, client, "/no-tickets")
  end

  @tag door: :tls
  test "an HTTP/2 connection carries the header's address to its row", ctx do
    client = open!(ctx, header(@one), alpn: ["h2"])
    assert {:ok, "h2"} = negotiated_alpn(client)
    send_raw(client, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" <> <<0::24, 4, 0, 0::32>>)

    assert_eventually(fn ->
      assert [[@one]] =
               rows("SELECT client_ip FROM inbound_connections WHERE tenant_id = $1", ctx)
    end)
  end

  @tag door: :plain
  @tag capture_log: true
  test "failed sign-ins block the client that made them and not its neighbour", ctx do
    update_reverse_site!(ctx.site, %{sign_in: :required})
    # Only a key of the installation's own shape counts as a guess.
    guess = [{"Authorization", "Bearer " <> mint_key!(ctx) <> "x"}]

    for _ <- 1..10 do
      client = open!(ctx, header(@one))
      assert {:ok, %{status: 401}} = get(ctx, client, "/guess", guess)
      close_client(client)
    end

    assert {:ok, %{status: 429}} = get(ctx, open!(ctx, header(@one)), "/guess", guess)
    assert {:ok, %{status: 401}} = get(ctx, open!(ctx, header(@other)), "/guess", guess)
  end

  @tag door: :plain
  test "a client signs in by the address in the header", ctx do
    client = create_client(ctx.tenant, %{auth_methods: [:ip], reverse_site_ids: [ctx.site.id]})
    create_proxy_ip(client, ctx.tenant, @one)
    update_reverse_site!(ctx.site, %{sign_in: :required, sign_in_methods: [:client_address]})

    assert {:ok, %{status: 200}} = get(ctx, open!(ctx, header(@one)), "/mine")

    # The same client through a balancer that listens on a dual-stack socket.
    mapped = "PROXY TCP6 ::ffff:#{@one} ::ffff:10.0.0.1 56324 443\r\n"
    assert {:ok, %{status: 200}} = get(ctx, open!(ctx, mapped), "/mine-mapped")

    assert {:ok, %{status: 401}} = get(ctx, open!(ctx, header(@other)), "/not-mine")
  end

  # The handshake tokens are shared out per address too: a client that says
  # nothing after its header must not hold them in the balancer's name.
  @tag door: :tls
  test "a pending handshake is held under the client's address", ctx do
    {:ok, socket} = connect(ctx.tls)
    :ok = :gen_tcp.send(socket, header(@one))

    assert_eventually(fn ->
      holders = :sys.get_state(ConnectionAdmission).holders
      assert is_map_key(holders, @one)
      refute is_map_key(holders, @balancer)
    end)

    :gen_tcp.close(socket)
  end

  defp mint_key!(ctx) do
    client =
      create_client(ctx.tenant, %{auth_methods: [:api_key], reverse_site_ids: [ctx.site.id]})

    ClientApiKey
    |> Ash.Changeset.for_create(:create, %{
      name: "guessed",
      client_id: client.id,
      tenant_id: ctx.tenant.id
    })
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
    |> then(& &1.__metadata__.plaintext_key)
  end

  defp header(source), do: "PROXY TCP4 #{source} 10.0.0.1 56324 443\r\n"

  defp port(ctx), do: Map.fetch!(ctx, ctx.door)

  defp connect(port),
    do: :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, nodelay: true], 5_000)

  defp open!(ctx, header, opts \\ []) do
    assert {:ok, client} = open(ctx, header, opts)
    client
  end

  # A connection as a balancer opens it: the header first, then the client's
  # own bytes, a TLS handshake included.
  defp open(ctx, header, opts \\ []) do
    with {:ok, socket} <- connect(port(ctx)),
         :ok <- :gen_tcp.send(socket, header) do
      start_client(ctx, socket, opts)
    end
  end

  defp start_client(%{door: :plain}, socket, _opts), do: {:ok, %{transport: :tcp, socket: socket}}

  defp start_client(%{door: :tls} = ctx, socket, opts) do
    tls = [
      verify: :verify_none,
      server_name_indication: String.to_charlist(ctx.host),
      alpn_advertised_protocols: Keyword.get(opts, :alpn, ["http/1.1"])
    ]

    with {:ok, socket} <- :ssl.connect(socket, tls, 5_000),
         do: {:ok, %{transport: :ssl, socket: socket}}
  end

  defp get(ctx, client, path, headers \\ []) do
    request =
      build_h1_request("GET", path, [{"Host", ctx.host}, {"Connection", "keep-alive"} | headers])

    with :ok <- send_raw(client, request), do: recv_http_response(client)
  end

  defp forwarded_for(ctx) do
    for request <- upstream_requests(ctx.upstream) do
      {_line, headers} = parse_h1_head(request)
      header_value(headers, "x-forwarded-for")
    end
  end

  defp assert_recorded_from(ctx, path, address) do
    await_recorded_exchange(ctx.tenant.id, path)

    assert_eventually(fn ->
      assert [[^address]] =
               rows("SELECT client_ip FROM inbound_connections WHERE tenant_id = $1", ctx)
    end)
  end

  defp rows(sql, ctx) do
    {:ok, %{rows: rows}} = TrafficRepo.query(sql, [Ecto.UUID.dump!(ctx.tenant.id)])
    rows
  end

  defp limit_connections_per_address(limit) do
    key = {ConnectionAdmission, :max_connections_per_ip}
    :persistent_term.put(key, limit)
    on_exit(&ConnectionAdmission.restore_max_connections_per_ip/0)
  end

  defp put_forward_setting(value) do
    original = Application.get_env(:alternera, :proxy_protocol_enabled, false)
    Application.put_env(:alternera, :proxy_protocol_enabled, value)
    on_exit(fn -> Application.put_env(:alternera, :proxy_protocol_enabled, original) end)
  end
end
