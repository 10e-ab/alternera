defmodule Alternera.Integration.ProxyProtocolSniffTest do
  @moduledoc """
  With `proxy_protocol_enabled`, the front door sniffs the first 6 bytes for a
  `PROXY ` header before anything else reads the socket. It used to DISCARD
  those bytes when they turned out to be ordinary traffic, so every connection
  from a client that does not speak PROXY protocol lost its first 6 bytes:

    * a TLS ClientHello arrived at protocol detection without its record
      header, classified as `:http1`, and had its handshake answered with a
      plaintext 400 — which the client can only report as
      `{:unsupported_record_type, 72}`
    * a plain request lost its method and failed as `:invalid_request_line`

  Both assert the SPECIFIC success, because the failure mode is a different
  answer on the same socket rather than no answer at all.

  A `CONNECT` had a failure of its own after that: the sniffed bytes come back
  from the socket as a read of their own, six bytes that end inside the word
  `CONNECT`, and the listener went on with those six bytes and without the
  rest of the head it had read since. The client got no answer. The node's own
  requests through the port send no header, so every token fetch from an
  https address ended in `{:proxy, :tunnel_timeout}` (F4 of the Alternera
  Store simulation).
  """

  use Alternera.DataCase, async: false

  import Alternera.SecureIngressTestHelpers

  alias Alternera.Proxy.HttpProxyServer
  alias Alternera.Proxy.InternalHttpClient
  alias Alternera.ReverseProxyTestHelpers
  alias Alternera.Test.MtlsFixtures

  @moduletag :integration
  @moduletag :secure_ingress
  @moduletag timeout: 120_000

  setup do
    configure_endpoint_cert!()
    put_boot_feature(:secure_ingress, true)
    enable_proxy_protocol!()

    %{port: port} = start_forward_proxy!()
    %{port: port}
  end

  describe "a client that does not send a PROXY header" do
    test "still completes the TLS handshake (its ClientHello survives the sniff)", ctx do
      assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :none),
             "the sniffed bytes must be restored, or the ClientHello is misread as HTTP"

      assert {:ok, [protocol: _]} = :ssl.connection_information(sock, [:protocol])

      :ssl.close(sock)
    end

    test "still has its request line parsed (no 400 from a truncated method)", ctx do
      {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", ctx.port, [:binary, active: false], 5_000)

      request = "GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\n\r\n"
      :ok = :gen_tcp.send(sock, request)

      assert {:ok, response} = :gen_tcp.recv(sock, 0, 5_000)

      refute response =~ "400 Bad Request",
             "losing the first 6 bytes truncates the method, got: #{inspect(response)}"

      assert response =~ "HTTP/1.1 407",
             "an unauthenticated absolute-form request should be challenged, " <>
               "got: #{inspect(response)}"

      :gen_tcp.close(sock)
    end

    test "still has its CONNECT read and answered", ctx do
      assert "HTTP/1.1 407" <> _ = connect_in_parts(ctx.port, [connect_head()])
    end

    test "has its CONNECT answered when it is one of the node's own requests", ctx do
      tenant = ReverseProxyTestHelpers.create_reverse_tenant!()
      assert HttpProxyServer.bound_port() == ctx.port

      # Nothing listens on the target, so the proxy's own 502 is the answer
      # that says the CONNECT was read and the token in it accepted.
      assert {:error, {:unreachable, %{reason: {:proxy, {:unexpected_status, 502}}}}} =
               InternalHttpClient.request(
                 "GET",
                 "https://localhost:#{ReverseProxyTestHelpers.refused_port()}/token",
                 [],
                 nil,
                 tenant_id: tenant.id,
                 timeout: 5_000
               )
    end
  end

  # What the sniff did to every CONNECT, the network can do to any: the first
  # segment ends inside the method.
  test "a CONNECT whose first segment ends inside the word is answered without the setting",
       ctx do
    Application.put_env(:alternera, :proxy_protocol_enabled, false)
    <<first::binary-size(4), rest::binary>> = connect_head()

    assert "HTTP/1.1 407" <> _ = connect_in_parts(ctx.port, [first, rest])
  end

  defp connect_head, do: "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n"

  defp connect_in_parts(port, parts) do
    {:ok, sock} =
      :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, nodelay: true], 5_000)

    for part <- parts do
      :ok = :gen_tcp.send(sock, part)
      Process.sleep(100)
    end

    assert {:ok, response} = :gen_tcp.recv(sock, 0, 5_000)
    :gen_tcp.close(sock)
    response
  end

  defp enable_proxy_protocol! do
    original = Application.get_env(:alternera, :proxy_protocol_enabled, false)
    Application.put_env(:alternera, :proxy_protocol_enabled, true)
    on_exit(fn -> Application.put_env(:alternera, :proxy_protocol_enabled, original) end)
  end
end
