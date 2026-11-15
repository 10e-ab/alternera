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
  """

  # async: false — starts the forward listener (its bound port is a global
  # :persistent_term).
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.SecureIngressTestHelpers
  import AlterneraProxy.TestHelpers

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
