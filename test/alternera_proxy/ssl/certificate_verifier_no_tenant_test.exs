defmodule AlterneraProxy.SSL.CertificateVerifierNoTenantTest do
  @moduledoc """
  Two hardenings of the upstream TLS dial (TLS-7 in
  `docs/PROXY_SECURITY_REVIEW.md`).

  A dial with no tenant has no verification policy to read. The HTTP/2
  connector and the WebSocket upgrade used to dial it with `verify_none`;
  it now gets what a tenant gets by default, the installation's trusted
  roots and a
  hostname check.

  `:ssl.connect` answers an option it refuses with the option's value, and
  one of the options is the tenant's decrypted upstream client key. The
  reason is scrubbed before it is returned to code that logs it.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.H2Connector
  alias AlterneraProxy.ReverseProxyTestHelpers
  alias AlterneraProxy.SSL.CertificateVerifier
  alias AlterneraProxy.SSL.TrustStore

  describe "default_ssl_options/1" do
    test "verifies the peer against the installation's trusted roots and for the hostname" do
      opts = CertificateVerifier.default_ssl_options("upstream.example")

      assert opts[:verify] == :verify_peer
      assert opts[:cacerts] == TrustStore.anchors(nil)
      assert opts[:cacerts] != []
      assert Keyword.has_key?(opts, :customize_hostname_check)
    end
  end

  describe "scrub_connect_error/1" do
    test "takes the value out of a refused option" do
      secret = {:RSAPrivateKey, "the tenant's key"}

      assert CertificateVerifier.scrub_connect_error({:options, {:key, secret}}) ==
               {:options, {:key, :redacted}}

      assert CertificateVerifier.scrub_connect_error({:options, {:certs_keys, [%{key: secret}]}}) ==
               {:options, {:certs_keys, :redacted}}

      assert CertificateVerifier.scrub_connect_error({:options, [key: secret]}) ==
               {:options, :redacted}
    end

    test "leaves every other reason as it is" do
      for reason <- [:timeout, :closed, {:tls_alert, {:unknown_ca, ~c"x"}}, :econnrefused] do
        assert CertificateVerifier.scrub_connect_error(reason) == reason
      end
    end

    # Pins what OTP answers today: if a later release reports a refused key
    # under another shape, this is the test that says so.
    test "covers what :ssl answers for a key it refuses" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listener)
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

      opts = [verify: :verify_none, certs_keys: [%{cert: [<<1, 2, 3>>], key: :not_a_key}]]
      assert {:error, reason} = :ssl.connect(socket, opts, 1_000)

      assert reason == {:options, {:key, :not_a_key}}
      refute inspect(CertificateVerifier.scrub_connect_error(reason)) =~ "not_a_key"
    end
  end

  describe "a TLS dial with no tenant" do
    # A listener whose certificate no trust store vouches for. Reports how
    # its side of the handshake ended.
    defp self_signed_listener do
      cert = ReverseProxyTestHelpers.generate_self_signed_cert("127.0.0.1")
      [{:Certificate, cert_der, _}] = :public_key.pem_decode(cert.cert_pem)
      [{key_type, key_der, _}] = :public_key.pem_decode(cert.key_pem)

      {:ok, listener} =
        :ssl.listen(0, [
          :binary,
          active: false,
          reuseaddr: true,
          cert: cert_der,
          key: {key_type, key_der},
          alpn_preferred_protocols: ["h2"]
        ])

      {:ok, {_ip, port}} = :ssl.sockname(listener)
      parent = self()

      spawn_link(fn ->
        {:ok, transport} = :ssl.transport_accept(listener, 5_000)

        case :ssl.handshake(transport, 5_000) do
          {:ok, socket} ->
            send(parent, {:server_handshake, :completed})
            :ssl.close(socket)

          {:error, reason} ->
            send(parent, {:server_handshake, {:failed, reason}})
        end
      end)

      port
    end

    test "the HTTP/2 connector refuses a certificate it cannot verify" do
      port = self_signed_listener()

      assert {:error, _reason} =
               H2Connector.open("127.0.0.1", port, :https, connect_timeout_ms: 2_000)

      assert_receive {:server_handshake, outcome}, 5_000
      assert {:failed, _alert} = outcome
    end
  end
end
