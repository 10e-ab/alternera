defmodule AlterneraProxy.Integration.ConnectAuthorityGrammarTest do
  @moduledoc """
  A `CONNECT` names its target in the request line, and both forward legs
  took that host as written: it went to the certificate manager, to the SSRF
  resolver and to `:gen_tcp.connect/4`, all of which convert it with
  `String.to_charlist/1`. A host that is not valid UTF-8 raised there — in
  the certificate manager when the tenant intercepts, taking leaf minting
  down for every tenant.

  Both legs now refuse a target that is not a hostname or an IP literal with
  `400`, before anything downstream reads it.
  """

  # async: false — shared-mode sandbox so the listener's handler processes can
  # reach the Repo (secure_ingress_scheme_test.exs precedent).
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.SecureIngressTestHelpers
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Test.MtlsFixtures

  @moduletag :integration
  @moduletag :secure_ingress
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  # Not valid UTF-8, and not a hostname.
  @hostile_host <<0xFF, ".a.b.c">>

  setup do
    configure_endpoint_cert!()
    put_boot_feature(:secure_ingress, true)

    tenant = create_tenant()
    proxy_user = create_proxy_user(tenant, %{auth_methods: [:password], auth_match: :any})

    %{port: port} = start_forward_proxy!()

    %{
      port: port,
      auth: basic_auth_header(proxy_user.username, proxy_user.__metadata__[:plaintext_password])
    }
  end

  @tag :capture_log
  test "the plain leg answers 400 to a CONNECT whose host is not a hostname", ctx do
    sock = tcp_connect!(ctx.port)

    :ok =
      :gen_tcp.send(
        sock,
        "CONNECT " <> @hostile_host <> ":443 HTTP/1.1\r\n" <> ctx.auth <> "\r\n\r\n"
      )

    assert {:ok, response} = :gen_tcp.recv(sock, 0, 5_000)
    assert response =~ "HTTP/1.1 400", "expected a 400, got: #{inspect(response)}"
    :gen_tcp.close(sock)
  end

  @tag :capture_log
  test "the TLS leg answers 400 to a CONNECT whose host is not a hostname", ctx do
    assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :none, alpn: ["http/1.1"])

    :ok =
      :ssl.send(
        sock,
        "CONNECT " <> @hostile_host <> ":443 HTTP/1.1\r\n" <> ctx.auth <> "\r\n\r\n"
      )

    assert {:ok, response} = recv_response(sock)
    assert response =~ "HTTP/1.1 400", "expected a 400, got: #{inspect(response)}"
    :ssl.close(sock)
  end

  @tag :capture_log
  test "a well-formed CONNECT is still served after a refused one", ctx do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, upstream_port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)

    refused = tcp_connect!(ctx.port)

    :ok =
      :gen_tcp.send(
        refused,
        "CONNECT " <> @hostile_host <> ":443 HTTP/1.1\r\n" <> ctx.auth <> "\r\n\r\n"
      )

    _ = :gen_tcp.recv(refused, 0, 5_000)
    :gen_tcp.close(refused)

    sock = tcp_connect!(ctx.port)

    :ok =
      :gen_tcp.send(
        sock,
        "CONNECT 127.0.0.1:#{upstream_port} HTTP/1.1\r\n" <> ctx.auth <> "\r\n\r\n"
      )

    assert {:ok, response} = :gen_tcp.recv(sock, 0, 5_000)
    assert response =~ "HTTP/1.1 200", "expected a 200, got: #{inspect(response)}"
    :gen_tcp.close(sock)
  end
end
