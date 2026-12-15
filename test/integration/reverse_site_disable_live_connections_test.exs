defmodule Alternera.Integration.ReverseSiteDisableLiveConnectionsTest do
  @moduledoc """
  Disabling or deleting a reverse site must stop traffic on the connections
  already pinned to it, not only refuse new ones (finding REV-8 of
  `docs/PROXY_SECURITY_REVIEW.md`).

  A reverse connection is pinned to its site when it is admitted. Each test
  establishes a connection, proves it serves, takes the site out of service
  and expects the connection to be closed, while a connection to another site
  of the same tenant goes on serving.
  """

  # async: false — starts the forward and reverse listeners, which share the
  # VM-wide ConnectionTracker tables and listener app env.
  use Alternera.DataCase, async: false

  import Alternera.SecureIngressTestHelpers,
    only: [start_forward_proxy!: 0, start_plain_upstream!: 1]

  alias Alternera.ReverseProxyTestHelpers, as: RP

  @moduletag :integration
  @moduletag timeout: 60_000

  @h2_preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  setup do
    upstream = start_plain_upstream!("live-upstream-ok")
    tenant = RP.create_reverse_tenant!()

    [site, other_site] =
      for prefix <- ["gone", "stays"] do
        host = RP.unique_hostname(prefix)
        {cert, _fixture} = RP.create_server_certificate!(tenant, hostname: host)

        site =
          RP.create_reverse_site!(tenant,
            hostnames: [host],
            upstream_scheme: :http,
            upstream_host: "127.0.0.1",
            upstream_port: upstream.port,
            server_certificate_id: cert.id
          )

        %{site: site, host: host}
      end

    listeners = RP.start_reverse_listeners!()
    # The tracker tables belong to the forward listener's init; production
    # runs both listeners, so start it to give reverse connections a row.
    start_forward_proxy!()

    %{
      http_port: listeners.http_port,
      tls_port: listeners.tls_port,
      site: site.site,
      host: site.host,
      other_host: other_site.host
    }
  end

  defp destroy!(site),
    do: Ash.destroy!(site, action: :destroy, authorize?: false, tenant: site.tenant_id)

  defp connect!(port) do
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 5_000)
    sock
  end

  defp get(sock, host) do
    :ok =
      :gen_tcp.send(sock, "GET / HTTP/1.1\r\nHost: #{host}\r\nConnection: keep-alive\r\n\r\n")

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

  defp await_tcp_close(sock), do: await_close(&:gen_tcp.recv(sock, 0, &1), 2_000)

  # A keep-alive connection to each site, both proven to serve.
  defp two_served_connections(ctx) do
    for host <- [ctx.host, ctx.other_host] do
      sock = connect!(ctx.http_port)
      assert {:ok, response} = get(sock, host)
      assert response =~ "HTTP/1.1 200"
      refute response =~ ~r/connection:\s*close/i, "the connection must stay open to test it"
      sock
    end
  end

  test "disabling a site closes its HTTP/1.1 keep-alive connection and no other", ctx do
    [sock, other_sock] = two_served_connections(ctx)

    RP.set_reverse_site_enabled!(ctx.site, false)

    assert {:closed, _} = await_tcp_close(sock)

    assert {:ok, response} = get(other_sock, ctx.other_host)
    assert response =~ "HTTP/1.1 200"
  end

  # F44: a connection resolves the site's sign-in settings once, when it is
  # admitted. Tightening them closes the connections admitted under the old
  # ones; an edit that leaves them alone does not.
  @tag capture_log: true
  test "tightening sign-in closes the site's keep-alive connection and no other", ctx do
    [sock, other_sock] = two_served_connections(ctx)

    RP.update_reverse_site!(ctx.site, %{sign_in: :required})

    assert {:closed, _} = await_tcp_close(sock)

    assert {:ok, response} = get(other_sock, ctx.other_host)
    assert response =~ "HTTP/1.1 200"

    fresh = connect!(ctx.http_port)
    assert {:ok, response} = get(fresh, ctx.host)
    assert response =~ "HTTP/1.1 401"
  end

  test "an edit that leaves sign-in alone keeps the site's connection", ctx do
    [sock, _other_sock] = two_served_connections(ctx)

    RP.update_reverse_site!(ctx.site, %{send_traceparent: not ctx.site.send_traceparent})

    assert {:ok, response} = get(sock, ctx.host)
    assert response =~ "HTTP/1.1 200"
  end

  test "deleting a site closes its HTTP/1.1 keep-alive connection and no other", ctx do
    [sock, other_sock] = two_served_connections(ctx)

    destroy!(ctx.site)

    assert {:closed, _} = await_tcp_close(sock)

    assert {:ok, response} = get(other_sock, ctx.other_host)
    assert response =~ "HTTP/1.1 200"
  end

  test "disabling a site sends GOAWAY on its HTTP/2 connection and closes it", ctx do
    assert {:ok, %{socket: tls}} = RP.open_tls_client(ctx.tls_port, sni: ctx.host, alpn: ["h2"])
    assert {:ok, "h2"} = :ssl.negotiated_protocol(tls)

    :ok = :ssl.send(tls, [@h2_preface, <<0::24, 4, 0, 0::32>>])

    # The server's SETTINGS proves the codec is running, i.e. the
    # connection has been admitted and tagged.
    assert {:ok, <<_len::24, 4, _rest::binary>>} = :ssl.recv(tls, 0, 5_000)

    RP.set_reverse_site_enabled!(ctx.site, false)

    assert {:closed, frames} = await_close(&:ssl.recv(tls, 0, &1), 8_000)
    assert goaway?(frames), "expected a GOAWAY before the close, got #{inspect(frames)}"
  end

  defp goaway?(<<len::24, type, _flags, _sid::32, _payload::binary-size(len), rest::binary>>),
    do: type == 7 or goaway?(rest)

  defp goaway?(_), do: false
end
