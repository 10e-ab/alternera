defmodule AlterneraProxy.Integration.ForwardProxyErrorAnswersTest do
  @moduledoc """
  Answers the forward door gives on its own, checked on the wire.

    * F24 (`docs/CONFORMANCE_FINDINGS.md`): an error answer says
      `Connection: close`, because the door closes the connection after it.
      It used to say `keep-alive` and close anyway, so a client that believed
      it pooled a dead connection.
    * A request on an inbound protocol the tenant turned off is a 403 whose
      body names the refusal (`BridgePolicy.refusal_body/1`). It used to put
      its words in the status line and send no body.
    * F14: an `http://` origin that answers the h2c preface with HTTP/1.1,
      reached through the door's H1→H2 bridge, is not "unreachable". With
      HTTP/1.1 outbound the door falls back to its H1 pool; without it the
      502 says the origin speaks HTTP/1.1 only.
  """

  # async: false — starts the forward listener (its bound port is a global
  # :persistent_term).
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.SecureIngressTestHelpers
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.Streaming.H2AlpnCache

  @moduletag :integration
  @moduletag :use_traffic_repo
  @moduletag timeout: 30_000

  test "a head that cannot parse is answered 400 with Connection: close, then closed" do
    %{port: port} = start_forward_proxy!()
    sock = connect!(port)

    :ok = :gen_tcp.send(sock, "INVALID CONNECTION PREFACE\r\n\r\n")
    answer = read_until_closed(sock, "")

    assert answer =~ ~r/\AHTTP\/1\.1 400 /
    assert answer =~ "Connection: close\r\n"
    refute answer =~ "keep-alive"
  end

  test "HTTP/1.1 turned off for the tenant is a 403 naming the refusal, then closed" do
    tenant = set_tenant!(create_tenant(), %{allowed_inbound_protocols: [:h2c, :h2]})
    proxy_user = create_proxy_user(tenant)
    auth = Base.encode64("#{proxy_user.username}:#{proxy_user.__metadata__[:plaintext_password]}")

    %{port: port} = start_forward_proxy!()
    sock = connect!(port)

    :ok =
      :gen_tcp.send(
        sock,
        "GET http://127.0.0.1:9/inbound-off HTTP/1.1\r\nHost: 127.0.0.1:9\r\n" <>
          "Proxy-Authorization: Basic #{auth}\r\n\r\n"
      )

    answer = read_until_closed(sock, "")

    assert answer =~ ~r/\AHTTP\/1\.1 403 Forbidden\r\n/
    assert answer =~ "Connection: close\r\n"

    assert answer =~
             ~r/\r\n\r\nInbound protocol not allowed for this tenant \(inbound_protocol_not_allowed\)\z/
  end

  describe "an HTTP/1.1-only origin reached through the H1→H2 bridge (F14)" do
    setup do
      H2AlpnCache.clear()
      on_exit(&H2AlpnCache.clear/0)
      :ok
    end

    test "is served from the H1 pool when the tenant allows HTTP/1.1 outbound" do
      tenant =
        set_tenant!(create_tenant(), %{
          allowed_outbound_protocols: [:http1, :https1, :h2c, :h2],
          outbound_protocol_preference: :http2
        })

      origin = start_plain_upstream!("h1-only-origin")
      answer = forward_get(tenant, origin.port, "/fallback")

      assert answer =~ ~r/\AHTTP\/1\.1 200 /
      assert answer =~ "h1-only-origin"
      assert :counters.get(origin.hits, 1) == 2, "the h2c attempt, then the H1 pool"
    end

    test "is a 502 naming HTTP/1.1 when the tenant allows no HTTP/1.1 outbound" do
      tenant = set_tenant!(create_tenant(), %{allowed_outbound_protocols: [:h2c, :h2]})
      origin = start_plain_upstream!("h1-only-origin")
      answer = forward_get(tenant, origin.port, "/no-h1")

      assert answer =~ ~r/\AHTTP\/1\.1 502 /
      assert answer =~ "Upstream 127.0.0.1:#{origin.port} speaks HTTP/1.1 only"
      refute answer =~ "unreachable"
      refute answer =~ "connect failed"
    end
  end

  # One proxied GET as `tenant`'s proxy user; the whole answer up to close.
  defp forward_get(tenant, origin_port, path) do
    proxy_user = create_proxy_user(tenant)
    auth = Base.encode64("#{proxy_user.username}:#{proxy_user.__metadata__[:plaintext_password]}")
    %{port: port} = start_forward_proxy!()
    sock = connect!(port)

    :ok =
      :gen_tcp.send(
        sock,
        "GET http://127.0.0.1:#{origin_port}#{path} HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n" <>
          "Proxy-Authorization: Basic #{auth}\r\nConnection: close\r\n\r\n"
      )

    read_until_closed(sock, "")
  end

  defp connect!(port) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    sock
  end

  # Returns once the proxy closes the socket; a connection kept open would
  # time out here and fail the test.
  defp read_until_closed(sock, acc) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, data} -> read_until_closed(sock, acc <> data)
      {:error, :closed} -> acc
    end
  end
end
