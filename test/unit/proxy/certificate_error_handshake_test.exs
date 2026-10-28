defmodule AlterneraProxy.Proxy.CertificateErrorHandshakeTest do
  @moduledoc """
  `classify_ssl_error/1` attributes `certificate_unknown` and `bad_record_mac`
  by reading OTP's free-text alert description. The unit tests pin that text
  verbatim; these run real OTP handshakes so an OTP upgrade that rewords it
  fails here instead of silently turning the rows back into `:unknown`.

  The clients that send these alerts (Java, curl) are not available in CI, so
  a TCP relay between an OTP client that does not trust the server and an
  OTP server rewrites the client's rejection into what those clients send:

    * Java: `certificate_unknown` (TLS 1.2, where the alert travels in
      plaintext and the relay can swap its description).
    * curl/OpenSSL over TLS 1.3: a plaintext alert record in place of the
      encrypted one, which OTP in `wait_finished` refuses unread.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.CertificateError

  # Record content types (RFC 8446 §5.1) and alert descriptions (§6).
  @alert 21
  @application_data 23
  @fatal 2
  @certificate_unknown 46
  @unknown_ca 48

  setup_all do
    # pkix_test_data's default key cannot serve a TLS 1.3 handshake on
    # OTP 29 (the server answers illegal_parameter to the ClientHello).
    cert = [digest: :sha256, key: {:namedCurve, :secp256r1}]

    %{server_config: server} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: cert, intermediates: [], peer: cert},
        client_chain: %{root: cert, intermediates: [], peer: cert}
      })

    {:ok, server_opts: server}
  end

  test "a Java-style certificate_unknown from the client is a Client: Unknown CA", ctx do
    # TLS 1.2: the untrusting client's alert is a plaintext record; send
    # certificate_unknown in its place, as JSSE does.
    rewrite = fn
      @alert, _body -> {@alert, <<@fatal, @certificate_unknown>>}
      type, body -> {type, body}
    end

    reason = failed_handshake(ctx, :"tlsv1.2", rewrite)

    assert {:tls_alert, {:certificate_unknown, _}} = reason
    assert {:alert_unknown_ca, message} = CertificateError.classify_ssl_error(reason)
    assert message =~ "certificate_unknown"
  end

  test "a curl-style plaintext alert under TLS 1.3 is a Client: Unknown CA", ctx do
    # TLS 1.3: the client's first protected record after the server's flight
    # is its encrypted alert; send it in plaintext instead, as OpenSSL does.
    rewrite = fn
      @application_data, _body -> {@alert, <<@fatal, @unknown_ca>>}
      type, body -> {type, body}
    end

    reason = failed_handshake(ctx, :"tlsv1.3", rewrite)

    assert {:tls_alert, {:bad_record_mac, _}} = reason
    assert {:alert_unknown_ca, message} = CertificateError.classify_ssl_error(reason)
    assert message =~ "TLS 1.3"
  end

  test "an alert the client sends unaltered is attributed to the client", ctx do
    reason = failed_handshake(ctx, :"tlsv1.3", fn type, body -> {type, body} end)

    assert {:tls_alert, {:unknown_ca, _}} = reason
    assert {:alert_unknown_ca, _} = CertificateError.classify_ssl_error(reason)
  end

  # Runs one handshake through the relay with a client that trusts nothing,
  # and returns the server side's error reason.
  defp failed_handshake(ctx, version, rewrite) do
    {:ok, listen} =
      :ssl.listen(0, ctx.server_opts ++ [versions: [version], active: false, reuseaddr: true])

    {:ok, {_, server_port}} = :ssl.sockname(listen)
    relay_port = start_relay(server_port, rewrite)
    test_pid = self()

    spawn_link(fn ->
      {:ok, transport} = :ssl.transport_accept(listen, 5_000)
      send(test_pid, {:server_handshake, :ssl.handshake(transport, 5_000)})
    end)

    client_opts = [
      versions: [version],
      verify: :verify_peer,
      cacerts: [],
      server_name_indication: :disable,
      active: false
    ]

    assert {:error, _} = :ssl.connect(~c"localhost", relay_port, client_opts, 5_000)
    assert_receive {:server_handshake, {:error, reason}}, 5_000
    :ssl.close(listen)
    reason
  end

  # Forwards server bytes untouched and client bytes record by record through
  # `rewrite`, so the test controls exactly what the server receives.
  defp start_relay(server_port, rewrite) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, relay_port} = :inet.port(listen)

    spawn_link(fn ->
      {:ok, client} = :gen_tcp.accept(listen, 5_000)
      {:ok, server} = :gen_tcp.connect(~c"localhost", server_port, [:binary, active: false])
      spawn_link(fn -> pipe(server, client) end)
      relay_records(client, server, rewrite, <<>>)
    end)

    relay_port
  end

  defp pipe(from, to) do
    with {:ok, data} <- :gen_tcp.recv(from, 0),
         :ok <- :gen_tcp.send(to, data) do
      pipe(from, to)
    else
      _ -> :gen_tcp.close(to)
    end
  end

  defp relay_records(from, to, rewrite, buffer) do
    case buffer do
      <<type, major, minor, len::16, body::binary-size(len), rest::binary>> ->
        {type, body} = rewrite.(type, body)

        case :gen_tcp.send(to, <<type, major, minor, byte_size(body)::16, body::binary>>) do
          :ok -> relay_records(from, to, rewrite, rest)
          {:error, _} -> :gen_tcp.close(from)
        end

      _incomplete ->
        case :gen_tcp.recv(from, 0) do
          {:ok, data} -> relay_records(from, to, rewrite, buffer <> data)
          {:error, _} -> :gen_tcp.close(to)
        end
    end
  end
end
