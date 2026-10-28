defmodule AlterneraProxy.Integration.ProxyProtocolSniffTest do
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
  """

  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.SecureIngressTestHelpers

  alias AlterneraProxy.Test.MtlsFixtures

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
  end

  defp enable_proxy_protocol! do
    original = Application.get_env(:alternera_proxy, :proxy_protocol_enabled, false)
    Application.put_env(:alternera_proxy, :proxy_protocol_enabled, true)
    on_exit(fn -> Application.put_env(:alternera_proxy, :proxy_protocol_enabled, original) end)
  end
end
