defmodule Alternera.Integration.TenantDisableLiveConnectionsTest do
  @moduledoc """
  Disabling a tenant must stop traffic on connections that were already
  established when the flag flipped, not only refuse new identities.

  Identity is resolved once per connection and the codecs never re-check it,
  so before `ConnectionTracker.close_tenant/2` an HTTP/1.1 keep-alive
  connection kept serving the disabled tenant's requests, on both doors, for
  as long as it stayed busy.

  Each test establishes a connection, proves it serves, disables the tenant
  and then expects the connection to be closed.
  """

  # async: false — starts the forward and reverse listeners, which share the
  # VM-wide ConnectionTracker tables and listener app env.
  use Alternera.DataCase, async: false

  import Alternera.SecureIngressTestHelpers,
    only: [
      start_forward_proxy!: 0,
      start_plain_upstream!: 1,
      basic_auth_header: 2,
      configure_endpoint_cert!: 0,
      put_boot_feature: 2,
      register_cert!: 2,
      refresh_cert_store!: 0,
      absolute_get: 4,
      request!: 2
    ]

  import Alternera.TestHelpers, only: [create_tenant: 0, create_client: 2]

  alias Alternera.Proxy.ConnectionTracker
  alias Alternera.Repo
  alias Alternera.ReverseProxyTestHelpers, as: RP
  alias Alternera.SettingsCache
  alias Alternera.Test.MtlsFixtures

  @moduletag :integration
  @moduletag timeout: 60_000

  @h2_preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  defp disable!(tenant),
    do: Ash.update!(tenant, %{disabled: true}, action: :update, authorize?: false)

  defp connect!(port) do
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 5_000)
    sock
  end

  defp send_recv(sock, request) do
    :ok = :gen_tcp.send(sock, request)
    recv_response(sock, <<>>)
  end

  # One response: the head, plus a Content-Length body when there is one.
  defp recv_response(sock, acc) do
    with {idx, 4} <- :binary.match(acc, "\r\n\r\n"),
         head = binary_part(acc, 0, idx),
         [_, len] <- Regex.run(~r/content-length:\s*(\d+)/i, head) || [nil, "0"],
         true <- byte_size(acc) - idx - 4 >= String.to_integer(len) do
      {:ok, acc}
    else
      _incomplete ->
        case :gen_tcp.recv(sock, 0, 5_000) do
          {:ok, bytes} -> recv_response(sock, acc <> bytes)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  # Reads until the peer closes and returns whatever arrived on the way.
  # Fails if the connection is still open after `timeout` ms of silence.
  defp await_close(recv, timeout, acc \\ <<>>) do
    case recv.(timeout) do
      {:ok, bytes} -> await_close(recv, timeout, acc <> bytes)
      {:error, :closed} -> {:closed, acc}
      {:error, reason} -> flunk("connection still open (#{inspect(reason)}), got #{inspect(acc)}")
    end
  end

  defp await_tcp_close(sock, timeout \\ 2_000),
    do: await_close(&:gen_tcp.recv(sock, 0, &1), timeout)

  describe "forward door, HTTP/1.1 with basic auth" do
    setup do
      upstream = start_plain_upstream!("live-upstream-ok")
      tenant = create_tenant()
      client = create_client(tenant, %{})
      auth = basic_auth_header(client.username, client.__metadata__[:plaintext_password])
      %{port: port} = start_forward_proxy!()

      request = fn path ->
        "GET http://127.0.0.1:#{upstream.port}#{path} HTTP/1.1\r\n" <>
          "Host: 127.0.0.1:#{upstream.port}\r\n#{auth}\r\nConnection: keep-alive\r\n\r\n"
      end

      connect_request =
        "CONNECT 127.0.0.1:#{upstream.port} HTTP/1.1\r\n" <>
          "Host: 127.0.0.1:#{upstream.port}\r\n#{auth}\r\n\r\n"

      %{
        port: port,
        tenant: tenant,
        client: client,
        request: request,
        connect_request: connect_request
      }
    end

    # The connection carries the client it started with. Switching the
    # client off dropped its cached sign-in and left the connection served.
    test "switching the client off closes an established keep-alive connection", ctx do
      sock = connect!(ctx.port)
      assert {:ok, first} = send_recv(sock, ctx.request.("/before"))
      assert first =~ "HTTP/1.1 200"

      Ash.update!(ctx.client, %{active: false}, authorize?: false)

      assert {:closed, _} = await_tcp_close(sock, 8_000)

      fresh = connect!(ctx.port)
      assert {:ok, control} = send_recv(fresh, ctx.request.("/fresh"))
      assert control =~ "HTTP/1.1 407"
      :gen_tcp.close(fresh)
    end

    test "switching the client off closes an established CONNECT tunnel", ctx do
      sock = connect!(ctx.port)
      assert {:ok, established} = send_recv(sock, ctx.connect_request)
      assert established =~ ~r/^HTTP\/1\.1 200/
      assert {:error, :timeout} = :gen_tcp.recv(sock, 0, 500), "the tunnel must be open"

      Ash.update!(ctx.client, %{active: false}, authorize?: false)

      assert {:closed, _} = await_tcp_close(sock, 8_000)
    end

    test "disabling the tenant closes an established keep-alive connection", ctx do
      sock = connect!(ctx.port)
      assert {:ok, first} = send_recv(sock, ctx.request.("/before"))
      assert first =~ "HTTP/1.1 200"
      assert first =~ "live-upstream-ok"
      refute first =~ ~r/connection:\s*close/i, "the connection must stay open to test it"

      disable!(ctx.tenant)

      assert {:closed, _} = await_tcp_close(sock)

      # And a new connection is refused at identity establishment, as before.
      fresh = connect!(ctx.port)
      assert {:ok, control} = send_recv(fresh, ctx.request.("/fresh"))
      assert control =~ "HTTP/1.1 407"
      :gen_tcp.close(fresh)
    end

    test "disabling the tenant closes an established CONNECT tunnel", ctx do
      sock = connect!(ctx.port)
      assert {:ok, established} = send_recv(sock, ctx.connect_request)
      assert established =~ ~r/^HTTP\/1\.1 200/
      assert {:error, :timeout} = :gen_tcp.recv(sock, 0, 500), "the tunnel must be open"

      disable!(ctx.tenant)

      # A tunnel may have no drain target, in which case it is killed rather
      # than signalled; either way it must not survive the grace window.
      assert {:closed, _} = await_tcp_close(sock, 8_000)
    end

    test "a disable this node's write hook never saw is closed by the sweep", ctx do
      sock = connect!(ctx.port)
      assert {:ok, first} = send_recv(sock, ctx.request.("/before"))
      assert first =~ "HTTP/1.1 200"

      # What another node's write looks like from here: the row changes, no
      # hook runs on this node, and the settings refresh brings the flag in.
      {1, _} =
        Repo.update_all(
          from(t in "tenants", where: t.id == type(^ctx.tenant.id, :binary_id)),
          set: [disabled: true]
        )

      SettingsCache.update_tenant_settings_sync(ctx.tenant.id, %{ctx.tenant | disabled: true})

      assert {:ok, still} = send_recv(sock, ctx.request.("/still-open"))
      assert still =~ "live-upstream-ok", "nothing has closed the connection yet"

      ConnectionTracker.close_disabled_tenants()

      assert {:closed, _} = await_tcp_close(sock)
    end
  end

  describe "forward door, TLS leg authenticated by client certificate" do
    setup do
      configure_endpoint_cert!()
      put_boot_feature(:secure_ingress, true)

      upstream = start_plain_upstream!("live-upstream-ok")
      tenant = create_tenant()
      client = create_client(tenant, %{auth_methods: [:client_cert], auth_match: :any})
      register_cert!(tenant, client)
      refresh_cert_store!()
      %{port: port} = start_forward_proxy!()

      %{port: port, tenant: tenant, upstream: upstream}
    end

    test "disabling the tenant closes the established leg", ctx do
      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      first = request!(sock, absolute_get(ctx.upstream.port, "/before", [], "keep-alive"))
      assert first =~ "HTTP/1.1 200"
      assert first =~ "live-upstream-ok"

      disable!(ctx.tenant)

      assert {:closed, _} = await_close(&:ssl.recv(sock, 0, &1), 8_000)
    end
  end

  describe "reverse door" do
    setup do
      upstream = start_plain_upstream!("live-upstream-ok")
      tenant = RP.create_reverse_tenant!()
      host = RP.unique_hostname("live")
      {cert, _fixture} = RP.create_server_certificate!(tenant, hostname: host)

      RP.create_reverse_site!(tenant,
        hostnames: [host],
        upstream_scheme: :http,
        upstream_host: "127.0.0.1",
        upstream_port: upstream.port,
        server_certificate_id: cert.id
      )

      listeners = RP.start_reverse_listeners!()
      # The tracker tables belong to the forward listener's init; production
      # runs both listeners, so start it to give reverse connections a row.
      start_forward_proxy!()

      %{http_port: listeners.http_port, tls_port: listeners.tls_port, tenant: tenant, host: host}
    end

    test "disabling the tenant closes an HTTP/1.1 keep-alive connection", ctx do
      sock = connect!(ctx.http_port)

      assert {:ok, first} =
               send_recv(
                 sock,
                 "GET / HTTP/1.1\r\nHost: #{ctx.host}\r\nConnection: keep-alive\r\n\r\n"
               )

      assert first =~ "HTTP/1.1 200"
      refute first =~ ~r/connection:\s*close/i, "the connection must stay open to test it"

      disable!(ctx.tenant)

      assert {:closed, _} = await_tcp_close(sock)
    end

    test "disabling the tenant sends GOAWAY on an HTTP/2 connection and closes it", ctx do
      assert {:ok, %{socket: tls}} =
               RP.open_tls_client(ctx.tls_port, sni: ctx.host, alpn: ["h2"])

      assert {:ok, "h2"} = :ssl.negotiated_protocol(tls)

      :ok = :ssl.send(tls, [@h2_preface, <<0::24, 4, 0, 0::32>>])

      # The server's SETTINGS proves the codec is running, i.e. the
      # connection has been admitted and tagged.
      assert {:ok, <<_len::24, 4, _rest::binary>>} = :ssl.recv(tls, 0, 5_000)

      disable!(ctx.tenant)

      assert {:closed, frames} = await_close(&:ssl.recv(tls, 0, &1), 8_000)
      assert goaway?(frames), "expected a GOAWAY before the close, got #{inspect(frames)}"
    end
  end

  defp goaway?(<<len::24, type, _flags, _sid::32, _payload::binary-size(len), rest::binary>>),
    do: type == 7 or goaway?(rest)

  defp goaway?(_), do: false
end
